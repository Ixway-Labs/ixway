defmodule Ixway.Observe.Blocks.Store do
  @moduledoc """
  Persists a block walk, with content gated by policy and identity never gated.

  ## Why this split exists

  Capture depends on installation and key policy and is time-limited.
  Derivation must still produce prefix graphs, attribution and waste reports
  when operators choose to discard bodies.

  It does not have to work that way. Everything the derivation needs is
  **metadata**: block hashes, their positions, their lengths, and the section
  and role they sat in. None of that is the prompt. It is computed at
  settlement from bytes already in hand, so it exists whether or not those
  bytes are ever written down.

  What *is* the prompt — `content` and `preview` — is the optional tier,
  written only when the virtual key's capture policy allows and flagged
  `content_omitted` otherwise. This is the metadata-first capture posture applied
  one level down, and it is what makes `Ixway.Observe.Retention` able to forget
  a payload without disturbing a single attributed number.

  ## Idempotence

  `content_blocks` upserts `ON CONFLICT DO NOTHING` — a block seen again is the
  same block by construction, which is the entire point of content addressing.
  A re-walk (`put/4`) replaces a request's `request_blocks` rows and its
  sequence row, so re-deriving a request converges rather than accumulating.
  That is what makes `mix ixway.reingest` a re-run rather than a duplication.

  ## A sequence is stored as a suffix (ADR-0146)

  A settling request stores only the input positions its base — an earlier
  request on its key whose sequence it extends — does not supply, and a
  `block_sequences` row naming where the rest are. `Ixway.Observe.Blocks.Sequence`
  chooses the base and reconstructs; every reader of a request's input reads
  the reconstruction, never the rows. The content tier looks only at the
  blocks a request stores, since an inherited block exists — its base's rows
  name it — except where the base was requested on an earlier day or could
  not keep content this request may.

  ## Blocks already stored are read, not re-sent

  Every turn replays the conversation before it, so nearly every block a
  request carries was stored by an earlier turn. `put_batch/1` asks which of
  its hashes exist first, and encodes and sends only the new ones. Upserting
  the lot instead meant JSON-encoding every block's content on every turn —
  hundreds of kilobytes a request, on the settlement writer — and shipping it
  to Postgres to be discarded on conflict; it was most of the writer's block
  time in the load lane (ADR-0143). The same read answers the two
  backfills below, which used to ask separately. The upsert still carries
  `ON CONFLICT DO NOTHING`, because another node can store a hash between the
  read and the write, and its rows go in hash order so two writers inserting
  overlapping blocks take their locks in the same order.
  """

  import Ecto.Query

  alias Ixway.Observe.{Block, Blocks, ContentBlock, NestedToolCalls, NetworkTargets, ToolAsked}
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Repo

  # Enough to recognize a block in an inspector, short enough that a preview is
  # not a backdoor around the content policy.
  @preview_bytes 200

  @doc """
  Writes the walk for one request.

  `store_content?` decides only whether the payload is kept. Hashes, lengths,
  positions, and the request's derived block columns are written either way.
  `opts` may carry the walk's `:message_count` (`Blocks.walk_counted/1`),
  which accretion reads.
  """
  @spec put(
          request_id :: binary(),
          blocks :: [Block.t()],
          store_content? :: boolean(),
          direction :: :input | :output,
          opts :: [message_count: non_neg_integer() | nil]
        ) :: :ok
  def put(request_id, blocks, store_content?, direction \\ :input, opts \\ []) do
    meta = if opts[:message_count], do: %{message_count: opts[:message_count]}, else: %{}
    put_batch([{request_id, blocks, store_content?, direction, meta}])
  end

  # Postgres caps a statement at 65,535 parameters; ContentBlock rows carry
  # 27 fields, so this chunk size stays well inside. `request_blocks` rows go
  # in one statement of nine array parameters, whatever their number.
  @content_chunk 2_000

  # Held shared by every storage transaction and exclusively by
  # `Retention.sweep_unreferenced/1`, which is what the foreign keys into
  # `content_blocks` used to guarantee: a block this writer has just seen
  # exist is not deleted before the row naming it commits (ADR-0146).
  @references_lock 20_260_929

  @doc "The advisory lock a block reference is written under (ADR-0146)."
  @spec references_lock() :: pos_integer()
  def references_lock, do: @references_lock

  @doc """
  Writes the walks for a whole commit batch in a fixed number of statements.

  Semantics match `put/4` applied per entry; what changes is the round-trip
  count — one content upsert, one backfill pass, one delete and one insert
  per direction, instead of three-plus statements per request.
  A hash carried by both a capturing and a non-capturing entry stores its
  content, which is what per-request `put/4` converges to via the backfill.

  An entry may carry a fifth element, a map of what the request's sequence
  row records: `:key_id`, `:requested_at` and `:message_count`. What it does
  not carry is read from the ledger.

  `fresh: true` says the requests were settled a moment ago and have no block
  rows yet — the settlement writer's case. The delete that makes a re-walk
  converge is skipped: it was a statement per direction per batch that never
  deleted a row, 5.7% of Postgres execution on the load lane (ADR-0145).
  And each input sequence is stored as a suffix over an earlier request's
  (ADR-0146, `Ixway.Observe.Blocks.Sequence`). A re-walk keeps the layout it
  had when its base still matches, and is otherwise stored whole, after the
  sequences built on it are written out.

  Everything is one transaction: a sequence row without its rows, or rows
  without their sequence row, would read as a different sequence.
  """
  @spec put_batch(
          entries :: [
            {request_id :: binary(), blocks :: [Block.t()], store_content? :: boolean(),
             direction :: :input | :output}
            | {request_id :: binary(), blocks :: [Block.t()], store_content? :: boolean(),
               direction :: :input | :output, meta :: map()}
          ],
          opts :: [fresh: boolean()]
        ) :: :ok
  def put_batch(entries, opts \\ [])

  def put_batch([], _opts), do: :ok

  def put_batch(entries, opts) do
    now = DateTime.utc_now()
    entries = Enum.map(entries, &normalize_entry/1)

    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.commit_without_flush!()
        Repo.query!("SELECT pg_advisory_xact_lock_shared($1)", [@references_lock])
        write_batch(entries, opts[:fresh] == true, now)
      end)

    :ok
  end

  defp write_batch(entries, fresh?, now) do
    entries = with_meta(entries)
    {inputs, outputs} = Enum.split_with(entries, &(&1.direction == :input))

    plans = if fresh?, do: plan_fresh(inputs, now), else: plan_rewalks(inputs)

    # The blocks the content tier has to look at: what each request stores,
    # and what it inherits too when its base was requested on an earlier day
    # — so every block of a sequence requested on a day reads as sent that
    # day — or could not keep content this request may.
    considered =
      Enum.map(inputs, fn entry ->
        plan = Map.fetch!(plans, entry.id)

        inherited_current? =
          plan.base_requested_on == sent_on(entry) and
            (plan.base_content_kept or not entry.store?)

        blocks =
          if inherited_current?,
            do: Enum.drop(entry.blocks, plan.base_len),
            else: entry.blocks

        %{entry | blocks: blocks}
      end) ++ outputs

    put_content(considered, now)

    # Identity tier. Ids are raw 16-byte UUIDs by here: the writer builds
    # ledger rows schemalessly, and `normalize_entry/1` dumps the rest.
    unless fresh?, do: delete_existing(entries)

    input_rows =
      Enum.flat_map(inputs, fn entry ->
        plan = Map.fetch!(plans, entry.id)
        for block <- Enum.drop(entry.blocks, plan.base_len), do: input_row(block, entry.id)
      end)

    output_rows =
      Enum.flat_map(outputs, fn entry ->
        Enum.map(entry.blocks, &request_block_row(&1, entry.id, "output", &1.cache_control))
      end)

    Sequence.insert_rows(input_rows ++ output_rows)

    sequence_rows =
      for %{blocks: [_ | _]} = entry <- inputs do
        meta = Map.put(entry.meta, :content_kept, entry.store?)
        plans |> Map.fetch!(entry.id) |> Sequence.row(entry.blocks, meta, now)
      end

    insert_sequences(sequence_rows, fresh?)
  end

  defp normalize_entry({id, blocks, store?, direction}),
    do: normalize_entry({id, blocks, store?, direction, %{}})

  defp normalize_entry({id, blocks, store?, direction, meta}),
    do: %{id: raw_id(id), blocks: blocks, store?: store?, direction: direction, meta: meta}

  # The key and request time a sequence row records and its base lookup is
  # scoped by, read from the ledger for entries that did not bring them.
  defp with_meta(entries) do
    missing =
      for %{meta: meta, id: id} <- entries,
          not (Map.has_key?(meta, :key_id) and Map.has_key?(meta, :requested_at)),
          do: id

    ledger =
      if missing == [] do
        %{}
      else
        Repo.all(
          from r in "gateway_requests",
            where: r.id in ^missing,
            select: {r.id, %{key_id: r.virtual_key_id, requested_at: r.requested_at}}
        )
        |> Map.new()
      end

    Enum.map(entries, fn entry ->
      meta =
        ledger
        |> Map.get(entry.id, %{})
        |> Map.merge(entry.meta)
        |> Map.put_new(:message_count, nil)
        |> Map.put_new(:key_id, nil)
        |> Map.put_new_lazy(:requested_at, &DateTime.utc_now/0)

      %{entry | meta: meta}
    end)
  end

  defp plan_fresh(inputs, now) do
    planned =
      inputs
      |> Enum.map(fn entry ->
        %{
          request_id: entry.id,
          blocks: entry.blocks,
          key_id: entry.meta.key_id,
          requested_at: entry.meta.requested_at
        }
      end)
      |> Sequence.plan(now)
      |> Map.new(&{&1.request_id, &1})

    Enum.reduce(inputs, planned, fn entry, plans ->
      Map.put_new_lazy(plans, entry.id, fn ->
        Sequence.whole(entry.id, entry.blocks, entry.meta.key_id)
      end)
    end)
  end

  # A re-walk (`put/4`, `mix ixway.reingest`) replaces a request's rows. Its
  # layout is kept when it still holds — same length, and a base whose hash
  # still matches the new walk where it is inherited — so the sequences built
  # on it stay valid. Otherwise those sequences are written out first, and
  # the request is stored whole.
  defp plan_rewalks(inputs) do
    existing = existing_sequences(Enum.map(inputs, & &1.id))
    Map.new(inputs, &{&1.id, rewalk_plan(&1, Map.get(existing, &1.id))})
  end

  defp rewalk_plan(entry, current) do
    whole = Sequence.whole(entry.id, entry.blocks, entry.meta.key_id)

    cond do
      is_nil(current) ->
        whole

      keeps_layout?(current, entry.blocks, whole.hashes) ->
        %{
          whole
          | base_id: current.base_id,
            base_len: current.base_len,
            chain_ids: current.chain_ids,
            chain_from: current.chain_from,
            chain_to: current.chain_to
        }

      true ->
        Sequence.release([entry.id])
        whole
    end
  end

  defp existing_sequences([]), do: %{}

  defp existing_sequences(ids) do
    Repo.all(
      from s in "block_sequences",
        left_join: b in "block_sequences",
        on: b.gateway_request_id == s.base_id,
        where: s.gateway_request_id in ^ids,
        select:
          {s.gateway_request_id,
           %{
             len: s.len,
             base_id: s.base_id,
             base_len: s.base_len,
             chain_ids: s.chain_ids,
             chain_from: s.chain_from,
             chain_to: s.chain_to,
             base_len_now: b.len,
             base_sequence_hash: b.sequence_hash,
             base_preamble_hash: b.preamble_hash,
             base_preamble_len: b.preamble_len
           }}
    )
    |> Map.new()
  end

  defp keeps_layout?(current, blocks, hashes) do
    current.len == length(blocks) and
      (is_nil(current.base_id) or base_still_matches?(current, hashes))
  end

  defp base_still_matches?(%{base_len_now: nil}, _hashes), do: false

  defp base_still_matches?(current, hashes) do
    inherited = current.base_len

    by_prefix =
      current.base_len_now == inherited and
        Enum.member?(hashes.ends, {inherited, current.base_sequence_hash})

    by_preamble =
      current.base_preamble_len == inherited and hashes.preamble_len == inherited and
        hashes.preamble_hash == current.base_preamble_hash

    by_prefix or by_preamble
  end

  defp insert_sequences([], _fresh?), do: :ok

  defp insert_sequences(rows, true) do
    Repo.insert_all("block_sequences", rows)
    :ok
  end

  defp insert_sequences(rows, false) do
    Repo.insert_all("block_sequences", rows,
      on_conflict: {:replace, rows |> hd() |> Map.keys() |> List.delete(:gateway_request_id)},
      conflict_target: [:gateway_request_id]
    )

    :ok
  end

  defp delete_existing(entries) do
    entries
    |> Enum.group_by(&Atom.to_string(&1.direction), & &1.id)
    |> Enum.each(fn {direction, ids} ->
      Repo.delete_all(
        from r in "request_blocks",
          where: r.gateway_request_id in ^ids and r.direction == ^direction
      )
    end)
  end

  # The day a request's blocks were sent: the day it was requested, which is
  # what `Retention.forget_content/2` has always measured a block's age by.
  defp sent_on(%{meta: %{requested_at: at}}), do: at |> naive() |> NaiveDateTime.to_date()

  defp naive(%DateTime{} = at), do: DateTime.to_naive(at)
  defp naive(%NaiveDateTime{} = at), do: at

  # Content tier: dedup across the batch by hash, preferring the
  # content-bearing variant when any carrying entry allows capture, and the
  # latest day any entry sent it.
  defp put_content(entries, now) do
    by_hash =
      Enum.reduce(entries, %{}, fn %{blocks: blocks, store?: store?} = entry, acc ->
        merge_blocks(acc, blocks, store?, sent_on(entry))
      end)

    known = known(Map.keys(by_hash))
    asked_text = asked_text_hashes(entries)

    by_hash
    |> Enum.reject(fn {hash, _entry} -> Map.has_key?(known, hash) end)
    |> Enum.sort_by(fn {hash, _entry} -> hash end)
    |> Enum.map(fn {hash, {block, store?, day}} ->
      content_block_row(block, store?, now, day, MapSet.member?(asked_text, hash))
    end)
    |> Enum.chunk_every(@content_chunk)
    |> Enum.each(
      &Repo.insert_all(ContentBlock, &1, on_conflict: :nothing, conflict_target: :hash)
    )

    # A block first seen under a no-capture key and seen again under a
    # capturing one would otherwise stay omitted forever, because the upsert
    # above does nothing on conflict. Fill it in rather than leave the
    # inspector permanently blank for content we are allowed to hold.
    capturable =
      for {hash, {block, true, _day}} <- by_hash,
          match?(%{omitted?: true}, known[hash]),
          do: block

    if capturable != [], do: backfill_content(capturable, now)

    # Same shape, same reason: a tool block first stored before call
    # signatures existed keeps a NULL one through every replay, because the
    # upsert does nothing on conflict. History is re-sent on every turn, so
    # filling it here heals a deployment within one more turn per session and
    # leaves `mix ixway.call_signatures` for blocks no live session replays.
    signed =
      for {hash, {%Block{call_sha256: sig} = block, _store?, _day}} <- by_hash,
          sig != nil,
          match?(%{unsigned?: true}, known[hash]),
          do: block

    if signed != [], do: backfill_signatures(signed)

    backfill_tool_columns(by_hash, known)

    backfill_derived(by_hash, known, asked_text)

    # At most once a day per block: what `Retention.forget_content/2` reads.
    known
    |> Enum.flat_map(fn {hash, %{last_sent_on: on}} ->
      {_block, _store?, day} = Map.fetch!(by_hash, hash)
      if Date.compare(on, day) == :lt, do: [{day, hash}], else: []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.each(fn {day, hashes} -> bump_last_sent(hashes, day) end)
  end

  @doc """
  The derived block columns for a request's ledger row.

  Written at settlement so the prefix candidate scan never depends on a
  deriver having run — see the migration's note on order independence.
  """
  @spec request_fields(blocks :: [Block.t()]) :: map()
  def request_fields([]), do: %{}

  def request_fields([first | _rest] = blocks) do
    visible = Blocks.visible_hashes(blocks)

    %{
      first_block_hash: first.hash,
      block_count: length(blocks),
      prefix_visible_block_count: length(visible),
      visible_sequence_hash: visible |> Blocks.sequence_hashes() |> List.last(),
      block_hash_version: Blocks.hash_version(),
      tools_fingerprint: Blocks.fingerprint(blocks, :tools),
      system_fingerprint: Blocks.fingerprint(blocks, :system)
    }
  end

  defp merge_blocks(acc, blocks, store_content?, day) do
    Enum.reduce(blocks, acc, fn block, acc ->
      Map.update(acc, block.hash, {block, store_content?, day}, fn {kept, allowed, latest} ->
        {kept, allowed or store_content?, Enum.max([latest, day], Date)}
      end)
    end)
  end

  defp raw_id(<<_::binary-16>> = raw), do: raw
  defp raw_id(id) when is_binary(id), do: Ecto.UUID.dump!(id)

  # The columns read from a block's bytes in hand, filled onto a block stored
  # before they existed, or under an older reading, when it is next sent.
  defp backfill_derived(by_hash, known, asked_text) do
    # And for an invocation (ADR-0289): a skill call or skill body stored
    # before the columns existed gains them when its history is next sent.
    invoked =
      for {hash, {%Block{invoked: %{}} = block, _store?, _day}} <- by_hash,
          match?(%{uninvoked?: true}, known[hash]),
          do: block

    if invoked != [], do: backfill_invocations(invoked)

    # And for network destinations: a use block stored before them, or read
    # under an earlier parser version, is read again from the bytes in hand.
    rescan = unscanned(by_hash, known)
    if rescan != [], do: backfill_network(rescan)

    # And for what a web call asked for: read again under a newer reader, or
    # when its text was withheld and a request that may keep it sends it.
    reask = unasked(by_hash, known, asked_text)
    if reask != [], do: backfill_asked(reask, asked_text)

    :ok
  end

  # The blocks whose asked-for text may be kept: those any request carrying
  # them may store a body for, or may read ephemerally (`ToolAsked`).
  defp asked_text_hashes(entries) do
    for %{blocks: blocks, store?: store?, meta: meta} <- entries,
        store? or Map.get(meta, :asked_text?, false),
        %Block{hash: hash} <- blocks,
        into: MapSet.new(),
        do: hash
  end

  defp content_block_row(%Block{} = block, store_content?, now, day, asked_text?) do
    encoded = if store_content?, do: Jason.encode!(block.canonical)

    block.tool
    |> tool_extras()
    |> Map.merge(invoked_columns(block))
    |> Map.put(:tool_network, NetworkTargets.column(block.block_type, block.canonical))
    |> Map.put(:tool_asked, ToolAsked.column(block.block_type, block.canonical, asked_text?))
    |> Map.merge(%{
      hash: block.hash,
      block_hash_version: Blocks.hash_version(),
      block_type: block.block_type,
      section: Atom.to_string(block.section),
      role: block.role,
      char_len: block.char_len,
      byte_len: block.byte_len,
      text_sha256: block.text_sha256,
      call_sha256: block.call_sha256,
      content: encoded,
      preview: encoded && String.slice(encoded, 0, @preview_bytes),
      content_omitted: not store_content?,
      tool_name: block.tool_name,
      tool_call_id: tool_call_id(block.tool),
      tool_is_error: block.tool[:is_error],
      tool_prompt_sha256s: block.tool[:prompt_sha256s],
      image_w: block.image_w,
      image_h: block.image_h,
      first_seen_at: now,
      last_sent_on: day
    })
  end

  # ADR-0289: what the block says was activated.
  defp invoked_columns(%Block{invoked: %{kind: kind, name: name}}),
    do: %{invoked_kind: kind, invoked_name: name}

  defp invoked_columns(%Block{}), do: %{invoked_kind: nil, invoked_name: nil}

  # The tool metadata that arrived after ADR-0278's call columns: operation
  # digests and a code-mode program's calls and evidence (ADR-0285).
  defp tool_extras(tool) do
    Map.merge(
      %{tool_input_sha256: tool[:input_sha256], tool_result_sha256: tool[:result_sha256]},
      NestedToolCalls.to_columns(tool[:program], tool[:script])
    )
  end

  # An input row's breakpoint is its request's, not its content's, and a
  # later sequence inherits the row: breakpoints live on the sequence row.
  defp input_row(%Block{} = block, request_id),
    do: request_block_row(block, request_id, "input", nil)

  defp request_block_row(%Block{} = block, request_id, direction, cache_control) do
    %{
      gateway_request_id: request_id,
      direction: direction,
      position: block.position,
      section: Atom.to_string(block.section),
      message_index: block.message_index,
      block_index: block.block_index,
      block_hash: block.hash,
      cache_control: cache_control,
      prefix_visible: block.prefix_visible
    }
  end

  # The stored state of each hash that exists: whether its content may still be
  # filled in, and whether its call signature is missing. One indexed read for
  # the batch, whatever its size — the array is a single parameter.
  defp known(hashes) do
    Repo.all(
      from c in ContentBlock,
        where: c.hash in ^hashes,
        select:
          {c.hash,
           %{
             omitted?: c.content_omitted and is_nil(c.content_forgotten_at),
             unsigned?: is_nil(c.call_sha256),
             untagged?: is_nil(c.tool_call_id),
             undigested?: is_nil(c.tool_input_sha256) and is_nil(c.tool_result_sha256),
             uninvoked?: is_nil(c.invoked_kind),
             network_version: fragment("(?->>'v')::int", c.tool_network),
             asked_version: fragment("(?->>'v')::int", c.tool_asked),
             asked_withheld?:
               fragment("coalesce((?->>'withheld')::boolean, false)", c.tool_asked),
             last_sent_on: c.last_sent_on
           }}
    )
    |> Map.new()
  end

  defp bump_last_sent(hashes, day) do
    Repo.update_all(
      from(c in ContentBlock, where: c.hash in ^hashes and c.last_sent_on < ^day),
      set: [last_sent_on: day]
    )

    :ok
  end

  defp backfill_signatures(blocks) do
    for %Block{hash: hash, call_sha256: signature} <- blocks do
      Repo.update_all(
        from(c in ContentBlock, where: c.hash == ^hash and is_nil(c.call_sha256)),
        set: [call_sha256: signature]
      )
    end

    :ok
  end

  # And again for a tool block's call metadata (ADR-0278): a block stored
  # before the columns existed gains them on its next send, which is what
  # lets a session already in flight pair its calls without capture. The
  # input/result digests arrived after the call metadata, so a tagged block
  # stored before them gains them on its next send too.
  defp backfill_tool_columns(by_hash, known) do
    tagged =
      for {hash, {%Block{tool: tool} = block, _store?, _day}} <- by_hash,
          is_map(tool),
          match?(%{untagged?: true}, known[hash]),
          do: block

    if tagged != [], do: backfill_tool_metadata(tagged)

    digested =
      for {hash, {%Block{tool: tool} = block, _store?, _day}} <- by_hash,
          is_map(tool),
          is_binary(tool[:input_sha256]) or is_binary(tool[:result_sha256]),
          match?(%{untagged?: false, undigested?: true}, known[hash]),
          do: block

    if digested != [], do: backfill_tool_digests(digested)
  end

  defp backfill_tool_metadata(blocks) do
    for %Block{hash: hash, tool: tool} <- blocks do
      Repo.update_all(
        from(c in ContentBlock, where: c.hash == ^hash and is_nil(c.tool_call_id)),
        set:
          [
            tool_call_id: tool_call_id(tool),
            tool_is_error: tool[:is_error],
            tool_prompt_sha256s: tool[:prompt_sha256s]
          ] ++ Map.to_list(tool_extras(tool))
      )
    end

    :ok
  end

  defp backfill_tool_digests(blocks) do
    for %Block{hash: hash, tool: tool} <- blocks do
      Repo.update_all(
        from(c in ContentBlock,
          where: c.hash == ^hash and is_nil(c.tool_input_sha256) and is_nil(c.tool_result_sha256)
        ),
        set: Map.to_list(tool_extras(tool))
      )
    end

    :ok
  end

  defp backfill_invocations(blocks) do
    for %Block{hash: hash} = block <- blocks do
      Repo.update_all(
        from(c in ContentBlock, where: c.hash == ^hash and is_nil(c.invoked_kind)),
        set: Map.to_list(invoked_columns(block))
      )
    end

    :ok
  end

  defp unscanned(by_hash, known) do
    version = NetworkTargets.version()
    use_types = NetworkTargets.use_block_types()

    for {hash, {%Block{block_type: type} = block, _store?, _day}} <- by_hash,
        type in use_types,
        # Only an older reading: a node still on an earlier release must not
        # rewrite a newer one back.
        match?(%{network_version: stored} when is_nil(stored) or stored < version, known[hash]),
        do: block
  end

  defp unasked(by_hash, known, asked_text) do
    version = ToolAsked.version()
    types = ToolAsked.block_types()

    for {hash, {%Block{block_type: type} = block, _store?, _day}} <- by_hash,
        type in types,
        row = known[hash],
        stale_asked?(row, version, MapSet.member?(asked_text, hash)),
        do: block
  end

  # Only an older reading, never a newer one back, as for networks; or a
  # withheld one that a request allowed to keep its text now carries.
  defp stale_asked?(nil, _version, _text?), do: false
  defp stale_asked?(%{asked_version: nil}, _version, _text?), do: true
  defp stale_asked?(%{asked_version: stored}, version, _text?) when stored < version, do: true

  defp stale_asked?(%{asked_version: version, asked_withheld?: true}, version, true),
    do: true

  defp stale_asked?(_row, _version, _text?), do: false

  defp backfill_asked(blocks, asked_text) do
    for %Block{hash: hash, block_type: type, canonical: canonical} <- blocks do
      # Text retention forgot is not written back (`Retention.forget_content/2`).
      Repo.update_all(
        from(c in ContentBlock,
          where: c.hash == ^hash,
          where: is_nil(c.tool_asked) or not fragment("? \\? 'forgotten'", c.tool_asked)
        ),
        set: [tool_asked: ToolAsked.column(type, canonical, MapSet.member?(asked_text, hash))]
      )
    end

    :ok
  end

  defp backfill_network(blocks) do
    for %Block{hash: hash, block_type: type, canonical: canonical} <- blocks do
      Repo.update_all(from(c in ContentBlock, where: c.hash == ^hash),
        set: [tool_network: NetworkTargets.column(type, canonical)]
      )
    end

    :ok
  end

  # The provider's id for the call: the use half names it, the result half
  # names the use it answers. Either way it is what pairs the two.
  defp tool_call_id(%{use_id: id}), do: id
  defp tool_call_id(%{result_of: id}), do: id
  defp tool_call_id(_tool), do: nil

  defp backfill_content(blocks, now) do
    for %Block{hash: hash} = block <- blocks do
      encoded = Jason.encode!(block.canonical)

      Repo.update_all(
        from(c in ContentBlock,
          where: c.hash == ^hash and c.content_omitted and is_nil(c.content_forgotten_at)
        ),
        set: [
          content: encoded,
          preview: String.slice(encoded, 0, @preview_bytes),
          content_omitted: false,
          first_seen_at: now
        ]
      )
    end

    :ok
  end
end
