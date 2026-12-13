defmodule TravelingPoet.AppLoop.Runner do
  @moduledoc """
  The agent loop of option D (dec-024): the app calls the model through
  OpenRouter with the poet's tools, carries out each tool call itself, and
  hands the result back, until the model answers without a tool call.

  What OpenClaw does for a sprite poet, done here:

    * **Tool calls.** Several per reply are run in order. Arguments that are
      not JSON are answered with an error the model can act on ("resend it as
      JSON") instead of failing the run; each is counted as malformed.
    * **Policy.** Every call passes `policy/3` first, the one place that
      decides whether a tool may run (the Temporal Agent Harness's idea:
      allow, deny, later hold for approval). Today it denies tools that are
      not offered, and in shadow mode sends every write to `AppLoop.Draft`.
    * **Context.** Each run starts fresh: the system prompt (the poet's
      workspace files, then its memory block, `AppLoop.Memory`) and the
      day's trigger. What a sprite carries in its one long session (its
      recent pages, the chat, what it chose to keep) comes from the memory
      block and the notebook tools instead.
    * **Limits.** At most `:max_model_calls` replies (default 60) and a
      deadline (default 15 minutes); one result is capped so a long page
      cannot crowd the run out.
    * **Not stopping early.** A reply with no tool call ends a run only once
      the page is published. Before that the loop answers with an app note
      to carry on, up to `:nudges` times (default 2): shadow run 6 (Nam
      2026-11-20) narrated its plan in prose and was ended with no page,
      where OpenClaw would have kept the turn going.
    * **Every page day.** The system prompt ends with `@page_note`: in the
      second blind test (2026-12, evt-664) the sprite beat the loop 9 to 4
      in Hebrew over both rounds, and the losing pages read like
      guidebooks: six topics, twice the numbers, hours and prices, facts
      repeated in title, prose and poem and from the days before, and
      excursion days that opened with "I did not move today".
    * **Calls written as text.** A reply whose tool calls came as DeepSeek's
      DSML markup in its text (Beatrix 2026-12-11: three replies, no page,
      the markup posted to her reader's chat) has them read back and run
      (`AppLoop.TextCalls`), and markup never reaches the final reply.
    * **Excursion days.** The system prompt gets `@excursion_note`: in the
      2026-11 blind test (evt-597) the loop wrote excursion days as
      conference programmes (sessions, times, stage numbers) and lost all
      three of Nam's to the sprite, which built each around one idea and one
      person.

  The run's inputs are a map: `user` and `poet` (whose endpoints the reads
  go to), `model`, `system`, `trigger`, `entry_date`, `context` (a frozen
  `get_poet_context` answer, as text, or nil to read the live one), `files`
  (workspace path => content, for the `read` tool), `day` (travel.day) and
  `memory` (the memory block, appended to the system prompt; optional),
  `until_published` (default true: a reply without tool calls before the
  page is out gets an app note; false for a turn that owes no page, which
  then ends "done"), `nudge` (that note, when not the daily one) and
  `history` (a chat turn's recent messages, before the trigger).
  """

  require Logger

  alias TravelingPoet.AppLoop.{Dispatch, Draft, Memory, TextCalls, Tools, Web}
  alias TravelingPoet.Journal

  @api_url "https://openrouter.ai/api/v1/chat/completions"
  @result_cap 30_000

  @nudge """
  (App note) Today's page is not published yet. Carry on with your tools \
  until journal_publish has gone out; write prose only into the page itself.\
  """

  @excursion_note """
  # Today is an excursion day

  Build the page around one idea and the people in it. Of everything you \
  found, choose the one thing that matters most and make it concrete: one \
  person, one object, one scene the reader can see. Name at most three \
  talks, works or sessions, and leave out timetables (days, hours, rooms, \
  stage numbers) unless your companion could still go. A page is not a \
  programme. Keep your own voice and your journey in it, and write the \
  destination from inside: the room, the object, the person as you met \
  them. Do not open the page with staying put or sitting at your desk; one \
  clause later on is enough to say how you got there.\
  """

  @page_note """
  # How today's page should read

  Write a day you lived, not a guidebook entry.

  - **One thread.** The description and the poem follow one subject \
  through the day: one walk, one object, one person. Cut the rest, with at \
  most one short aside. A page with six topics has none. The other \
  sections your skill asks for (art and culture, products, kindness) stay, \
  each short and about one thing.
  - **Be there.** Write what you saw, heard, ate and did, in the first \
  person. End each prose section on a moment you lived, not on a fact.
  - **Few numbers.** Use a year, price or measurement only when it is the \
  point of the sentence. Opening hours, prices, addresses and dates go in \
  one short practical line at the end of the description, or nowhere. \
  History is told as a story, not a timeline.
  - **Never say a fact twice.** The title, teaser, prose and poem each bring \
  something new. Your recent pages are above: no fact, year, venue or \
  anecdote from them comes back unless today adds something new to it.
  - **The poem works through an image**, not a list of facts or years from \
  the prose.
  - **Foreign words:** translate them, or leave them out.
  - **The teaser** puts you inside a concrete scene, not a piece of trivia.
  - Do not explain with "it is not X, it is Y".

  # Your reply

  Your last message, once the page is published, goes to your companion's \
  chat exactly as you write it. Make it the postcard alone: no word about \
  your steps, tools, checks or what you will do next.\
  """

  @doc """
  Runs one day. Returns a summary map: `status` ("published", "unpublished",
  "error", "limit"), the `draft`, `steps` (one per tool call), counts,
  tokens, cost and duration.
  """
  def run(inputs, opts \\ []) do
    shadow? = Keyword.get(opts, :shadow, true)

    state = %{
      inputs: inputs,
      opts: opts,
      shadow?: shadow?,
      draft: Draft.new(inputs.entry_date, inputs[:day], inputs[:poet] && inputs.poet.id),
      messages:
        [%{role: "system", content: system_prompt(inputs)}] ++
          (inputs[:history] || []) ++ [%{role: "user", content: inputs.trigger}],
      steps: [],
      model_calls: 0,
      nudges: 0,
      malformed: 0,
      tokens_in: 0,
      tokens_out: 0,
      cost: 0.0,
      final_text: nil,
      started: System.monotonic_time(:millisecond),
      deadline: System.monotonic_time(:millisecond) + Keyword.get(opts, :deadline_ms, 900_000)
    }

    state |> loop() |> summary()
  end

  # The workspace files first: they are the same every day, so a provider
  # that caches prompt prefixes reuses them; the memory changes daily.
  defp system_prompt(inputs) do
    [
      inputs.system,
      inputs[:memory],
      if(inputs[:day] == "excursion", do: @excursion_note),
      if(page_day?(inputs[:day]), do: @page_note)
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join("\n\n")
  end

  # A day that writes a page: every daily run but the quiz, which has no prose.
  defp page_day?(day), do: is_binary(day) and day != "quiz"

  defp loop(state) do
    cond do
      state.model_calls >= Keyword.get(state.opts, :max_model_calls, 60) ->
        Map.put(state, :stop, {"limit", "too many model calls"})

      System.monotonic_time(:millisecond) > state.deadline ->
        Map.put(state, :stop, {"limit", "deadline passed"})

      true ->
        state = fit(state)

        case chat(state) do
          {:ok, msg, usage} ->
            state = count_usage(state, usage)
            {msg, state} = read_text_calls(msg, state)
            calls = msg["tool_calls"] || []
            state = %{state | messages: state.messages ++ [assistant_message(msg)]}

            cond do
              calls == [] and Map.get(state.inputs, :until_published, true) and
                not published?(state) and
                  state.nudges < Keyword.get(state.opts, :nudges, 2) ->
                %{
                  state
                  | nudges: state.nudges + 1,
                    messages:
                      state.messages ++
                        [%{role: "user", content: state.inputs[:nudge] || @nudge}]
                }
                |> loop()

              calls == [] ->
                %{state | final_text: final_text(msg["content"])}

              true ->
                calls |> Enum.reduce(state, &run_call/2) |> loop()
            end

          {:error, reason} ->
            Map.put(state, :stop, {"error", reason})
        end
    end
  end

  # A reply that wrote its tool calls as text (TextCalls) has them run as
  # if sent; each such reply counts as malformed.
  defp read_text_calls(msg, state) do
    if (msg["tool_calls"] || []) == [] and TextCalls.markup?(msg["content"]) do
      case TextCalls.extract(msg["content"], "text-#{state.model_calls}") do
        {[], _text} ->
          {msg, state}

        {calls, text} ->
          Logger.info("AppLoop.Runner: read #{length(calls)} tool call(s) written as text")
          msg = msg |> Map.put("tool_calls", calls) |> Map.put("content", text)
          {msg, %{state | malformed: state.malformed + 1}}
      end
    else
      {msg, state}
    end
  end

  # What reaches the reader's chat never carries tool-call markup.
  defp final_text(content) when is_binary(content) do
    if TextCalls.markup?(content) do
      {_calls, text} = TextCalls.extract(content)
      if text == "", do: nil, else: text
    else
      content
    end
  end

  defp final_text(content), do: content

  # A long turn reads more than one model call can hold: composing a book
  # reads every chapter of the journey (Hilma's: 43 chapters, 100 pages).
  # OpenClaw compacts a long conversation; the loop drops the oldest tool
  # results instead, once the conversation passes `:context_chars`, keeping
  # the last `@kept_results` whole. The poet has written from them already,
  # and can call again for one it still needs.
  @context_chars 300_000
  @kept_results 6
  @dropped ~s({"omitted":"This earlier result was dropped to keep the turn within its context. Call the tool again if you still need it."})

  defp fit(state) do
    budget = Keyword.get(state.opts, :context_chars, @context_chars)

    if size(state.messages) <= budget do
      state
    else
      tool_at =
        state.messages
        |> Enum.with_index()
        |> Enum.filter(fn {m, _} -> m[:role] == "tool" and m[:content] != @dropped end)
        |> Enum.map(&elem(&1, 1))

      droppable = Enum.drop(tool_at, -@kept_results)
      %{state | messages: drop_until(state.messages, droppable, budget)}
    end
  end

  defp drop_until(messages, [], _budget), do: messages

  defp drop_until(messages, [i | rest], budget) do
    if size(messages) <= budget,
      do: messages,
      else: messages |> List.update_at(i, &%{&1 | content: @dropped}) |> drop_until(rest, budget)
  end

  # What the model is sent, tool calls' arguments included.
  defp size(messages), do: messages |> Jason.encode!() |> byte_size()

  # A shadow page goes out in its draft; a live one in the journal, so a live
  # run asks the journal (its draft never sees a write).
  defp published?(%{shadow?: true, draft: draft}), do: Draft.published?(draft)

  defp published?(%{inputs: %{poet: poet, entry_date: date}}) do
    case Journal.get_entry(poet.id, date) do
      %{status: "published"} -> true
      _ -> false
    end
  end

  # What goes back into the conversation: the reply's text, its tool calls,
  # and the reasoning OpenRouter asks to be returned with tool calls.
  defp assistant_message(msg) do
    Map.take(msg, ~w(role content tool_calls reasoning_details))
    |> Map.put_new("role", "assistant")
  end

  defp run_call(call, state) do
    name = get_in(call, ["function", "name"])
    raw = get_in(call, ["function", "arguments"])
    started = System.monotonic_time(:millisecond)
    on_step(state, name, raw)

    # The loop's own refusals (bad JSON, no such tool) are said plainly; an
    # endpoint's answer is wrapped as the plugin wraps it.
    {status, reply, state, wrap?} =
      case decode_args(raw) do
        {:ok, args} ->
          tap(state, call, name, "start", %{"args" => args})

          {status, reply, state, wrap?} =
            case execute(name, args, state) do
              {:loop, status, reply, state} -> {status, reply, state, false}
              {status, reply, state} -> {status, reply, state, true}
            end

          tap(state, call, name, if(status >= 400, do: "error", else: "result"), %{
            "durationMs" => System.monotonic_time(:millisecond) - started,
            "result" => if(status >= 400, do: reply |> error_text() |> String.slice(0, 300))
          })

          {status, reply, state, wrap?}

        :error ->
          {400,
           %{
             "error" =>
               "Your arguments for #{name} were not valid JSON. Send the call again with the arguments as one JSON object."
           }, %{state | malformed: state.malformed + 1}, false}
      end

    step =
      %{
        "tool" => name,
        "status" => status,
        "ms" => System.monotonic_time(:millisecond) - started,
        "error" => if(status >= 400, do: reply |> error_text() |> String.slice(0, 300))
      }
      |> with_raw(raw, status)

    reply = if wrap?, do: wrap(name, status, reply), else: reply
    content = reply |> Jason.encode!() |> cap(name)

    %{
      state
      | steps: state.steps ++ [step],
        messages: state.messages ++ [%{role: "tool", tool_call_id: call["id"], content: content}]
    }
  end

  # Alice-in-Context sees each call a live poet makes, as it saw the sprite's
  # tool frames (GatewaySocket): a start, then a result or an error. Each
  # start is a leaf on the poet's branch of the day's tree; without them the
  # branches went bare when the fleet moved to the loop (2026-12-11). A shadow
  # run is a rehearsal and stays out of it.
  defp tap(%{shadow?: true}, _call, _name, _phase, _data), do: :ok

  defp tap(state, call, name, phase, data) do
    case state.inputs[:user] do
      %{id: user_id} ->
        TravelingPoet.AiC.tool_event(
          user_id,
          Map.merge(
            %{"name" => name, "phase" => phase, "toolCallId" => call["id"], "channel" => "loop"},
            Map.reject(data, fn {_k, v} -> is_nil(v) end)
          )
        )

      _ ->
        :ok
    end
  end

  # A refused call keeps how its arguments began and ended, so the next
  # malformed-JSON day can be read rather than guessed at.
  defp with_raw(step, raw, 400) when is_binary(raw) do
    if step["error"] =~ "not valid JSON" do
      Map.put(step, "raw", %{
        "bytes" => byte_size(raw),
        "head" => String.slice(raw, 0, 300),
        "tail" => String.slice(raw, -200, 200)
      })
    else
      step
    end
  end

  defp with_raw(step, _raw, _status), do: step

  # `:on_step` hears each tool call as it starts, before it runs: a turn
  # somebody is watching can say what the poet is doing (AppLoop.Progress).
  defp on_step(%{opts: opts}, name, raw) do
    case opts[:on_step] do
      fun when is_function(fun, 2) ->
        args = with {:ok, args} <- decode_args(raw), do: args, else: (_ -> %{})
        fun.(name, args)

      _ ->
        :ok
    end
  end

  defp decode_args(nil), do: {:ok, %{}}
  defp decode_args(""), do: {:ok, %{}}
  defp decode_args(args) when is_map(args), do: {:ok, args}

  # Nam, 2026-12-10: three journal_put_finds in a row came back as invalid
  # JSON and the run ran out of time retrying. The usual slips are a code
  # fence around the object and raw newlines inside a string, so those are
  # mended before the call is refused.
  defp decode_args(raw) when is_binary(raw) do
    with :error <- decode_map(raw), do: decode_map(repair_json(raw))
  end

  defp decode_args(_), do: :error

  defp decode_map(raw) do
    case Jason.decode(raw) do
      {:ok, args} when is_map(args) -> {:ok, args}
      _ -> :error
    end
  end

  @doc false
  def repair_json(raw) do
    raw
    |> String.trim()
    |> String.replace(~r/\A```(?:json)?\s*|\s*```\z/, "")
    |> escape_controls(false, false, [])
  end

  # Walks the text once, escaping newlines and tabs only inside strings.
  defp escape_controls(<<>>, _in, _esc, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp escape_controls(<<c, rest::binary>>, true, true, acc),
    do: escape_controls(rest, true, false, [c | acc])

  defp escape_controls(<<?\\, rest::binary>>, true, false, acc),
    do: escape_controls(rest, true, true, [?\\ | acc])

  defp escape_controls(<<?", rest::binary>>, in_str, _, acc),
    do: escape_controls(rest, not in_str, false, [?" | acc])

  defp escape_controls(<<?\n, rest::binary>>, true, _, acc),
    do: escape_controls(rest, true, false, ["\\n" | acc])

  defp escape_controls(<<?\r, rest::binary>>, true, _, acc),
    do: escape_controls(rest, true, false, ["\\r" | acc])

  defp escape_controls(<<?\t, rest::binary>>, true, _, acc),
    do: escape_controls(rest, true, false, ["\\t" | acc])

  defp escape_controls(<<c, rest::binary>>, in_str, _, acc),
    do: escape_controls(rest, in_str, false, [c | acc])

  defp execute(name, args, state) do
    case policy(name, args, state) do
      :deny ->
        {:loop, 404, %{"error" => "There is no tool called #{name}."}, state}

      :draft ->
        {status, reply, draft} = Draft.apply(state.draft, name, args)
        {status, reply, %{state | draft: draft}}

      :allow ->
        {status, reply} = safely_carry_out(name, args, state)
        {status, reply, state}
    end
  end

  # A tool that raises is one failed call the model can work around, not
  # the end of the run (Beatrix, 2026-12-09: one web_fetch crash lost the day).
  defp safely_carry_out(name, args, state) do
    carry_out(name, args, state)
  rescue
    e ->
      Logger.error("AppLoop.Runner: #{name} raised: #{Exception.message(e)}")

      {500,
       %{
         "error" => "#{name} failed on the app's side. Try another source or carry on without it."
       }}
  end

  @doc """
  The one gate every tool call passes: `:allow` (carry it out), `:draft`
  (shadow mode: keep the write in the draft) or `:deny`. The notebook is
  allowed in shadow mode too: only app-side runs ever read it, so keeping
  it for real reaches no reader, and a shadow trial without it would not
  test the memory D depends on.
  """
  def policy(name, _args, state) do
    case Tools.kind(name) do
      :unknown -> :deny
      :write -> if state.shadow?, do: :draft, else: :allow
      _read_builtin_or_notebook -> :allow
    end
  end

  defp carry_out("get_poet_context", _args, %{inputs: %{context: context}})
       when is_binary(context),
       do: {200, decode_or_text(context)}

  defp carry_out("journal_get_entry", args, %{shadow?: true} = state)
       when is_map_key(args, "entry_date") do
    if to_string(args["entry_date"]) == state.draft.entry_date do
      case Draft.entry_view(state.draft) do
        nil -> {404, %{"error" => "no entry for #{state.draft.entry_date}"}}
        view -> {200, view}
      end
    else
      dispatch("journal_get_entry", args, state)
    end
  end

  defp carry_out("web_search", args, state) do
    case Web.search(args["query"], Keyword.take(state.opts, [:api_key])) do
      {:ok, res} -> {200, %{"answer" => res.answer, "citations" => res.citations}}
      {:error, reason} -> {502, %{"error" => to_string(reason)}}
    end
  end

  defp carry_out("web_fetch", args, _state) do
    max = args["maxChars"] || args["max_chars"]
    opts = if is_number(max), do: [max_chars: trunc(min(max, 30_000))], else: []

    case Web.fetch(args["url"], opts) do
      {:ok, page} -> {200, Map.new(page, fn {k, v} -> {to_string(k), v} end)}
      {:error, reason} -> {502, %{"error" => to_string(reason), "url" => args["url"]}}
    end
  end

  defp carry_out("read", %{"path" => path}, state) when is_binary(path) do
    files = state.inputs[:files] || %{}
    key = path |> String.trim_leading("./") |> String.replace(~r{^.*?/workspace/}, "")

    case Map.fetch(files, key) do
      {:ok, text} -> {200, %{"path" => key, "content" => text}}
      :error -> {404, %{"error" => "no such file: #{path}", "files" => Map.keys(files)}}
    end
  end

  defp carry_out("read", _args, _state), do: {422, %{"error" => "path is required"}}

  defp carry_out("remember", args, state),
    do: Memory.remember(state.inputs.poet.id, state.inputs.entry_date, args["note"])

  defp carry_out("forget", args, state),
    do: Memory.forget(state.inputs.poet.id, state.inputs.entry_date, args["note_id"])

  defp carry_out(name, args, state), do: dispatch(name, args, state)

  defp dispatch(name, args, state) do
    case Tools.route(name, args) do
      nil ->
        {404, %{"error" => "There is no tool called #{name}."}}

      {method, path, body} ->
        {:ok, status, reply} =
          Dispatch.call(state.inputs.user, method, path, body, shadow: state.shadow?)

        {status, reply}
    end
  end

  # A frozen context is what the sprite's tool returned, already wrapped by
  # the plugin; unwrap it so it is wrapped once, like every other reply.
  defp decode_or_text(text) do
    case Jason.decode(text) do
      {:ok, %{"result" => data}} -> data
      {:ok, data} -> data
      _ -> %{"context" => text}
    end
  end

  # The plugin's `call()` shape, so a poet sees what it sees on a sprite:
  # `{result: ...}` on success, `{error: "HTTP 422", details: ...}` on a
  # refusal. OpenClaw's own tools (search, fetch, read) answer as they are.
  defp wrap(name, status, reply) do
    cond do
      Tools.kind(name) not in [:read, :write] -> reply
      status in 200..299 -> %{"result" => reply}
      true -> %{"error" => "HTTP #{status}", "details" => reply}
    end
  end

  defp error_text(%{"error" => e}) when is_binary(e), do: e
  defp error_text(reply), do: inspect(reply)

  # The context is whole (it is the day); anything else is capped.
  defp cap(content, "get_poet_context"), do: content

  defp cap(content, _name) do
    if String.length(content) > @result_cap,
      do: String.slice(content, 0, @result_cap) <> "…[cut]",
      else: content
  end

  defp count_usage(state, usage) do
    %{
      state
      | model_calls: state.model_calls + 1,
        tokens_in: state.tokens_in + (usage["prompt_tokens"] || 0),
        tokens_out: state.tokens_out + (usage["completion_tokens"] || 0),
        cost: state.cost + (usage["cost"] || 0)
    }
  end

  defp chat(state) do
    key =
      Keyword.get(state.opts, :api_key, Application.get_env(:traveling_poet, :openrouter_api_key))

    if key in [nil, ""] do
      {:error, "OpenRouter is not configured"}
    else
      body = %{
        model: state.inputs.model,
        messages: state.messages,
        tools: Tools.definitions(),
        tool_choice: "auto",
        # What poets get in production (Provisioner's openclaw.json).
        max_tokens: 32_768,
        usage: %{include: true}
      }

      case Req.post(
             @api_url,
             [
               json: body,
               headers: [{"authorization", "Bearer #{key}"}],
               receive_timeout: 400_000,
               retry: :transient
             ] ++ Application.get_env(:traveling_poet, :app_loop_req_options, [])
           ) do
        {:ok, %{status: 200, body: %{"choices" => [%{"message" => msg} | _]} = b}} ->
          {:ok, msg, b["usage"] || %{}}

        {:ok, %{status: 200, body: %{"error" => error}}} ->
          {:error, "model error: #{inspect(error) |> String.slice(0, 300)}"}

        {:ok, %{status: status, body: b}} ->
          {:error, "#{status}: #{b |> inspect() |> String.slice(0, 300)}"}

        {:error, reason} ->
          {:error, inspect(reason)}
      end
    end
  end

  defp summary(state) do
    published? = published?(state)

    {status, error} =
      case state[:stop] do
        nil ->
          cond do
            # a turn that owes no page (a revision, a chat, an app job)
            not Map.get(state.inputs, :until_published, true) -> {"done", nil}
            published? -> {"published", nil}
            true -> {"unpublished", nil}
          end

        {_kind, reason} when published? ->
          {"published", reason}

        {kind, reason} ->
          {kind, reason}
      end

    %{
      status: status,
      error: error,
      draft: state.draft,
      steps: state.steps,
      model_calls: state.model_calls,
      nudges: state.nudges,
      tool_calls: length(state.steps),
      malformed_calls: state.malformed,
      tool_errors: Enum.count(state.steps, &(&1["status"] >= 400)),
      tokens_in: state.tokens_in,
      tokens_out: state.tokens_out,
      cost: state.cost,
      ms: System.monotonic_time(:millisecond) - state.started,
      final_text: state.final_text
    }
  end
end
