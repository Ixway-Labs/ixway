defmodule Ixway.Observe.Extract.Pilot.Review do
  @moduledoc "Private, offline human review of source digests without incumbent or candidate predictions."
  alias Ixway.Observe.Extract.Pilot.{Report, Runner, Schema}

  @doc "Creates a private review directory with blank labels and a self-contained review page."
  @spec write!(map(), map(), boolean(), String.t()) :: :ok
  # Explicit local CLI destination; no HTTP input reaches this file writer.
  # sobelow_skip ["Traversal.FileModule"]
  def write!(corpus, schema, soft, directory) do
    {:ok, _} = Schema.validate(schema)
    Runner.directory!(directory)

    Runner.write_new!(
      Path.join(directory, "review.json"),
      Report.review_template(corpus, schema, soft)
    )

    File.open!(Path.join(directory, "review.html"), [:write, :exclusive], fn file ->
      File.chmod!(Path.join(directory, "review.html"), 0o600)
      IO.binwrite(file, render(corpus, schema, soft))
      :file.sync(file)
    end)
  end

  @doc "Pairs source digests and review questions without exposing either set of predictions."
  @spec payload(map(), map(), boolean()) :: map()
  def payload(corpus, schema, soft) do
    %{
      "review" => Report.review_template(corpus, schema, soft),
      "items" =>
        corpus["items"]
        |> Enum.sort_by(&{&1["split"] != "calibration", &1["id"]})
        |> Enum.map(&Map.take(&1, ~w(id kind split state hard_products truncated baseline_stale))),
      "questions" =>
        Map.new(~w(turn session), fn kind ->
          {kind,
           Map.new(Schema.questions(kind, schema, soft), fn {axis, q} ->
             {axis,
              %{"instructions" => q["instructions"], "criteria" => Map.new(q["criteria"].values)}}
           end)}
        end)
    }
  end

  @doc "Renders the offline review page with the cohort embedded for local use."
  @spec render(map(), map(), boolean()) :: String.t()
  def render(corpus, schema, soft) do
    encoded = corpus |> payload(schema, soft) |> Jason.encode!() |> Base.encode64()

    """
    <!doctype html><html lang="en"><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'none'; base-uri 'none'; form-action 'none'">
    <title>Extraction source review</title>
    <style>
    body{font:16px system-ui,sans-serif;max-width:1100px;margin:24px auto;padding:0 20px;color:#17212d;background:#f7f8fa}
    nav{display:flex;gap:12px;align-items:center;flex-wrap:wrap;position:sticky;top:0;background:#f7f8fa;padding:12px 0}
    button,input,select{font:inherit;padding:6px}pre{white-space:pre-wrap;overflow-wrap:anywhere;background:white;padding:20px;border:1px solid #ccd4dd;max-height:55vh;overflow:auto}
    section{margin:16px 0}summary{cursor:pointer}label{display:block;margin:8px 0}#status{color:#445366}
    </style>
    <h1>Extraction source review</h1>
    <p>Read the visible work and apply the rubric before inspecting model predictions. This file contains private content and makes no network requests. Session digests still depend on generated turn summaries. Unseen work cannot resolve an outcome.</p>
    <p>Labels stay in memory until downloaded. Download before closing; import the saved JSON to continue. Keep both files private. Review calibration first and freeze thresholds before interpreting evaluation results.</p>
    <label>Reviewer <input id="reviewer" autocomplete="off" placeholder="Your name or reviewer ID"></label>
    <label>Resume saved labels <input id="import" type="file" accept="application/json,.json"></label>
    <nav><button id="prev">Previous</button><span id="position"></span><button id="next">Next</button><button id="download">Download labels</button><span id="status" role="status"></span></nav>
    <h2 id="heading"></h2><p id="context"></p><pre id="state"></pre><div id="axes"></div>
    <script type="application/json" id="payload">"#{encoded}"</script>
    <script>
    const data=JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(JSON.parse(document.getElementById('payload').textContent)),c=>c.charCodeAt(0))));
    let review=data.review,index=0;
    const el=id=>document.getElementById(id),status=text=>{el('status').textContent=text};
    function show(){
      const item=data.items[index];
      el('position').textContent=(index+1)+' / '+data.items.length;
      el('heading').textContent=item.kind+' · '+item.split+' · '+item.id;
      el('context').textContent='Hard products: '+(item.hard_products??'unavailable')+(item.truncated?' · Truncated input':'');
      el('state').textContent=item.state;el('axes').replaceChildren();
      el('prev').disabled=index===0;el('next').disabled=index===data.items.length-1;
      for(const [axis,q] of Object.entries(data.questions[item.kind])){
        const section=document.createElement('section'),label=document.createElement('label'),select=document.createElement('select');
        label.textContent=axis+' ';select.add(new Option('Unreviewed',''));
        for(const [key,definition] of Object.entries(q.criteria)){const option=new Option(key,key);option.title=definition;select.add(option)}
        select.value=review.labels[item.id][axis]??'';
        select.onchange=()=>{review.labels[item.id][axis]=select.value||null;status('Unsaved changes')};
        label.append(select);section.append(label);
        const details=document.createElement('details'),summary=document.createElement('summary'),rubric=document.createElement('p'),defs=document.createElement('ul');
        summary.textContent='Rubric and definitions';rubric.textContent=q.instructions;
        for(const [key,definition] of Object.entries(q.criteria)){const li=document.createElement('li');li.textContent=key+': '+definition;defs.append(li)}
        details.append(summary,rubric,defs);section.append(details);el('axes').append(section);
      }
    }
    el('prev').onclick=()=>{index--;show()};el('next').onclick=()=>{index++;show()};
    el('download').onclick=()=>{
      const reviewer=el('reviewer').value.trim();if(!reviewer){status('Enter a reviewer ID first');return}
      review.reviewer=reviewer;const url=URL.createObjectURL(new Blob([JSON.stringify(review,null,2)],{type:'application/json'}));
      const a=document.createElement('a');a.href=url;a.download='reviewed-labels.json';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);status('Labels downloaded');
    };
    el('import').onchange=async()=>{
      try{
        const file=el('import').files[0];if(!file||file.size>16777216)throw Error('Invalid file');
        const saved=JSON.parse(await file.text());
        if(saved.corpus_hash!==review.corpus_hash||saved.question_revision!==review.question_revision||saved.source!=='human'||typeof saved.reviewer!=='string'||!saved.labels||typeof saved.labels!=='object')throw Error('Revision mismatch');
        for(const [id,axes] of Object.entries(saved.labels)){
          const item=data.items.find(i=>i.id===id);if(!item||!axes||typeof axes!=='object'||Array.isArray(axes))throw Error('Invalid item');
          for(const [axis,value] of Object.entries(axes)){const q=data.questions[item.kind][axis];if(!q||(value!==null&&!Object.hasOwn(q.criteria,value)))throw Error('Invalid label')}
        }
        for(const [id,axes] of Object.entries(saved.labels))Object.assign(review.labels[id],axes);
        el('reviewer').value=saved.reviewer;show();status('Saved labels loaded');
      }catch(error){status('Cannot import: wrong revision or invalid labels')}
    };
    show();
    </script></html>
    """
  end
end
