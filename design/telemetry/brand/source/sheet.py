import sys, os
L = sys.argv[1]
u = lambda p: "file://" + os.path.join(L, p)
cell = lambda bg, src, h, label, fg="#8f9bb0": f'<figure style="background:{bg}"><img src="{u(src)}" style="height:{h}px"><figcaption style="color:{fg}">{label}</figcaption></figure>'
html = f'''<!doctype html><meta charset=utf-8><style>
body{{margin:0;padding:40px;background:#07090d;font:13px/1.4 ui-monospace,Menlo,monospace;color:#8f9bb0;width:1520px}}
h1{{margin:0 0 4px;color:#f2f5f8;font:600 15px ui-monospace,Menlo,monospace}} p{{margin:0 0 24px}}
.g{{display:grid;gap:12px;margin-bottom:12px}} figure{{margin:0;display:flex;flex-direction:column;justify-content:space-between;align-items:flex-start;gap:24px;padding:28px;border-radius:6px;border:1.5px solid #263040}}
figcaption{{font-size:12px}} .row{{display:flex;gap:14px;align-items:end}}
.sw{{display:flex;gap:10px}} .sw div{{width:150px;padding:12px;border-radius:6px;border:1.5px solid #263040}}
</style>
<h1>ixway · Shortest x · logo kit</h1><p>All artwork is filled outlines. One colour per placement. Colours are Telemetry tokens.</p>
<div class="g" style="grid-template-columns:1.6fr 1.6fr 1fr">
{cell("#f2f5f8","svg/ixway-lockup-ink.svg",64,"lockup · ink","#536075")}
{cell("#0f131a","svg/ixway-lockup-paper.svg",64,"lockup · paper")}
{cell("#c8f031","svg/ixway-lockup-ink.svg",40,"lockup · ink on lime","#0a0d12")}
</div>
<div class="g" style="grid-template-columns:repeat(5,1fr)">
{cell("#f2f5f8","svg/ixway-mark-ink.svg",90,"mark · ink","#536075")}
{cell("#0f131a","svg/ixway-mark-paper.svg",90,"mark · paper")}
{cell("#0f131a","svg/ixway-mark-lime.svg",90,"mark · lime")}
{cell("#f2f5f8","svg/ixway-lockup-stacked-ink.svg",110,"stacked · ink","#536075")}
{cell("#0f131a","svg/ixway-lockup-stacked-paper.svg",110,"stacked · paper")}
</div>
<div class="g" style="grid-template-columns:2fr 1fr 1fr">
<figure style="background:#0f131a"><div class="row">
<img src="{u('icons/icon-lime.svg')}" style="height:96px"><img src="{u('icons/icon-dark.svg')}" style="height:96px">
<img src="{u('icons/favicon.svg')}" style="height:32px"><img src="{u('icons/favicon.svg')}" style="height:16px">
<img src="{u('svg/ixway-mark-small-paper.svg')}" style="height:16px"><img src="{u('svg/ixway-mark-small-paper.svg')}" style="height:24px"></div>
<figcaption>app icons · favicon 32/16 · mark-small 16/24 (use below 24px)</figcaption></figure>
<figure style="background:#0f131a"><div class="row"><img src="{u('icons/icon-maskable.svg')}" style="height:96px;border-radius:50%"></div><figcaption>maskable · circle crop</figcaption></figure>
<figure style="background:#0f131a"><div class="sw" style="flex-direction:column;gap:6px;width:100%">
<div style="background:#0a0d12;color:#f2f5f8;width:auto">ink #0a0d12</div><div style="background:#f2f5f8;color:#0a0d12;width:auto">paper #f2f5f8</div>
<div style="background:#c8f031;color:#0a0d12;width:auto">lime #c8f031</div><div style="background:#07090d;color:#f2f5f8;width:auto">night #07090d</div></div><figcaption>colours</figcaption></figure>
</div>'''
open(sys.argv[2], "w").write(html)
