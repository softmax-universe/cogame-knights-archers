## Scripted and prompt policies over private squad observations.
##
## The game compiles accepted directives into replayed actuator masks.
##
##   PLAYER_PROMPT        a strategy in plain English -> this seat is an LLM seat
##   PLAYER_SCRIPTED      phalanx | stand           -> this seat is scripted
##   PLAYER_POLICY_LABEL  a free label for the replay's `register` record
##
## A seat that sets neither is `phalanx`. To field your own policy, reuse
## this image and set PLAYER_PROMPT:
##
##   coworld upload-policy coworld-knights-archers:latest --name my-warden \
##     --run /bin/knights-archers-player --secret-env PLAYER_PROMPT="<your strategy>"

import
  std/[json, monotimes, options, os, strutils, times],
  bitworld/[spriteprotocol, decision_trajectory],
  curly, whisky,
  kaz/[directives, llm]

const
  ConnectAttempts = 240      ## 240 x 500 ms = 2 minutes of dialling.
  ConnectRetryMs = 500
  RegistrationResends = 10   ## re-sends after the first, ~1 s apart.
  ResendEveryFrames = 24     ## ~1 s of frames at 24 Hz.
  ReconnectAttempts = 6      ## 6 x 500 ms of re-dialling after a live socket
                             ## dies, before accepting the game is gone.

proc registrationBlob*(kind, scripted, policy: string): string =
  var node = %*{
    "type": "register",
    "kind": kind,
    "policy": policy
  }
  if scripted.len > 0:
    node["scripted"] = %scripted
  else:
    node["scripted"] = newJNull()
  blobFromSpriteChat($node)

proc readyBlob*(): string =
  ## The Sprite v1 player-ready packet (0x85). Legitimate here in a way it is
  ## not for an ordinary player client: this seat sends NO inputs at all (the
  ## server computes every actuator mask), so the dead-reckoning hazard
  ## docs/PROTOCOL.md warns about cannot arise, and a fastMode server can
  ## advance the tick as soon as all four seats have acknowledged the frame.
  result = newString(1)
  result[0] = char(0x85)

when isMainModule:
  let url = getEnv("COWORLD_PLAYER_WS_URL", getEnv("COGAMES_ENGINE_WS_URL"))
  if url.len == 0:
    quit("COWORLD_PLAYER_WS_URL is not set", 1)
  let
    rawPrompt = getEnv("PLAYER_PROMPT").strip()
    scripted = getEnv("PLAYER_SCRIPTED").strip()
    llmEnabled = getEnv("COWORLD_LLM_ENABLED").strip().toLowerAscii() in ["1", "true", "yes"]
    kind = if rawPrompt.len > 0 or llmEnabled: "prompt" else: "scripted"
    prompt = if rawPrompt.len > 0: rawPrompt elif kind == "prompt": DefaultOperatorPrompt else: ""
    label = block:
      let explicit = getEnv("PLAYER_POLICY_LABEL").strip()
      if explicit.len > 0: explicit
      elif kind == "prompt": "prompt"
      elif scripted.len > 0: scripted
      else: "phalanx"
  let client = if kind == "prompt": newLlmClient() else: nil
  echo "knights-archers player: kind=", kind,
    " baseline=", (if scripted.len > 0: scripted else: "phalanx"),
    " label=", label

  proc dial(attempts: int): WebSocket =
    ## Bounded dialling. The game bakes its supersampled board render caches
    ## BEFORE it opens the listener (a viewer's first-message clock starts at
    ## connect, so nothing may be accepted until every frame can be assembled
    ## instantly), and the episode runner starts the players at the same
    ## instant as the game — so the first dial always lands on a closed port.
    for attempt in 0 ..< attempts:
      try:
        return newWebSocket(url)
      except CatchableError as error:
        if attempt == 0:
          echo "knights-archers player: game not listening yet (", error.msg,
            "); retrying"
        sleep(ConnectRetryMs)
    nil

  var socket = dial(ConnectAttempts)
  var episodeSelection: Option[PromptSelection]
  if socket == nil:
    quit("knights-archers player: game never accepted a connection", 1)
  echo "knights-archers player: connected"

  # Each session is wrapped: whisky's receiveMessage RAISES on a close frame or
  # a truncated read (only a timeout returns none), and mummy's send only
  # QUEUES — so the game's own quit(0) can outrun the flushed frame. A naive
  # player exits 1 on that race and fails certification intermittently
  # (cogame-raid 0.1.3). Exiting 0 on a dead socket is the fix.
  #
  # REGISTRATION IS RE-SENT, NOT SENT ONCE. Joins are slot-sequential, so a
  # seat whose slot is not the next open one is not admitted until the lower
  # slots have joined — and the lobby sends frames to a socket before it is
  # admitted, so the first registration AND a single re-send keyed on the first
  # received frame can both land while the seat has no index yet. The server
  # dropped them and the champion played the scripted baseline for the whole
  # episode (the paintball round-3 scar, 2026-08-25). The server now holds an
  # unappliable registration, and this end keeps re-sending it for the first
  # ~10 s of frames, which covers the lobby whichever seat connects first.
  # Registering twice is harmless: the server just re-reads the same fields.
  var reconnects = 0
  while true:
    var sessionFrames = 0
    try:
      socket.send(registrationBlob(kind, scripted, label), BinaryMessage)
      var resends = 0
      while true:
        let received = socket.receiveMessage()
        if received.isNone:
          continue                    ## a read timeout, not a closed socket
        let message = received.get()
        if message.kind == TextMessage:
          let decision = parseJson(message.data)
          if decision{"type"}.getStr() == "final":
            echo "knights-archers player: episode ", decision{"status"}.getStr()
            quit(0)
          if decision{"type"}.getStr() == "decision":
            let selection = promptSelection(decision["prompt_configuration"])
            if episodeSelection.isSome:
              doAssert episodeSelection.get() == selection, "prompt selection changed during episode"
            else:
              episodeSelection = some(selection)
            var reply = %*{
              "type": "action",
              "protocol": "kaz.player.v2",
              "id": decision["id"],
              "source": "llm"
            }
            let view = decision["view"]
            let timeoutSeconds = max(1, (decision["timeout_ms"].getInt() + 999) div 1000)
            var evidence = newDecisionAttempt($decision["id"].getInt() & "-" &
              $decision["slot"].getInt(), label, if client.disabled: aoFallback else: aoModel)
            if client.disabled:
              reply["source"] = %"fallback"
              reply["cause"] = %"no_credentials"
            else:
              let unitId = view["you"]["id"].getStr()
              var system = systemPromptFor(selection, view["you"]["role"].getStr())
              if client.model == "anthropic/claude-haiku-5.5":
                system = system.replace("\"cogs\":[{", "\"cog\":{").replace("\"}]}", "\"}}")
                system.add("\nReturn one cog object for " & unitId &
                  ", with exactly one intent. Put any strategy in the optional top-level note.")
              let user = userMessage(prompt, $view)
              let request = client.requestFor(system, user, decision["slot"].getInt(), unitId)
              evidence.prompt = %*[{"role": "system", "content": system},
                {"role": "user", "content": user}]
              evidence.request = parseJson(request.body)
              evidence.model = some(client.model)
              evidence.decoder = %*{"temperature": client.temperature,
                "max_tokens": client.maxOutputTokens}
              socket.send($( %*{"type": "attempt_started", "protocol": "kaz.player.v2",
                "id": decision["id"], "training_attempt": attemptEvidenceJson(evidence)}))
              let started = getMonoTime()
              var gotResponse = false
              var response: Response
              try:
                response = client.curl.post(request.url, request.headers, request.body, timeoutSeconds)
                gotResponse = true
              except CatchableError:
                reply["source"] = %"fallback"
                reply["cause"] = %"transport_error"
                reply["detail"] = %"model request transport error"
              if gotResponse:
                evidence.latencyMs = some(float((getMonoTime() - started).inMilliseconds))
                evidence.responseEvidence(response.headers, response.body)
                socket.send($( %*{"type": "attempt_response", "protocol": "kaz.player.v2",
                  "id": decision["id"], "training_attempt": attemptEvidenceJson(evidence)}))
                let completion = client.textOf(response)
                if completion.payload.isSome:
                  evidence.completionEvidence(completion.payload.get())
                  evidence.response = %completion.text
                if completion.ok:
                  let proposal = modelProposal(completion.text, evidence.request)
                  if proposal.ok:
                    reply["action"] = proposal.node
                  else:
                    reply["source"] = %"fallback"
                    reply["cause"] = %"parse_error"
                    reply["detail"] = %proposal.reason
                else:
                  reply["source"] = %"fallback"
                  reply["cause"] = %completion.cause
                  if response.code < 200 or response.code >= 300:
                    reply["detail"] = %("HTTP " & $response.code)
            reply["training_attempt"] = attemptEvidenceJson(evidence)
            socket.send($reply)
          continue
        if message.kind != BinaryMessage:
          continue
        inc sessionFrames
        if resends < RegistrationResends and
            sessionFrames mod ResendEveryFrames == 1:
          inc resends
          socket.send(registrationBlob(kind, scripted, label), BinaryMessage)
        socket.send(readyBlob(), BinaryMessage)
    except CatchableError as error:
      echo "knights-archers player: socket closed"
    # NEVER exit while the game is still serving: a seat that drops keeps its    # cogs for the whole episode and revives on reconnect, so a dropped socket
    # mid-episode is worth re-dialling and re-registering. Bounded on both
    # counts — a session that never received a frame means the game is winding
    # down (its shutdown grace still answers the route), and the re-dial is
    # capped — so this can never outlive the game or spin: the runner waits on
    # process exit either way.
    if sessionFrames == 0 or reconnects >= ReconnectAttempts:
      break
    inc reconnects
    echo "knights-archers player: re-dialling the seat (attempt ", reconnects, ")"
    socket = dial(ReconnectAttempts)
    if socket == nil:
      echo "knights-archers player: game is no longer listening, exiting cleanly"
      break
    echo "knights-archers player: reconnected, re-registering"
  quit(0)
