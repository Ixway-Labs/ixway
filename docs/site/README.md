# Read these pages at docs.ixway.ai

This folder holds the source of the Ixway documentation site. Read the pages at
**<https://docs.ixway.ai/>**. Many links between pages here work only on the
built site, so on GitHub they lead nowhere.

Start with the [homelab quickstart](https://docs.ixway.ai/quickstart-homelab.html)
or the [small-team quickstart](https://docs.ixway.ai/quickstart-team.html).

To change a page, edit its Markdown here and keep its links as `page.md`, with
no folder: the site puts every page in one place. `MIX_ENV=test mix docs.site`
builds the site into `doc/site/`. This file is not a page of the site.
