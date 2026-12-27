# ixway documentation

ixway is an open-source LLM gateway that you run yourself. Your coding agents
and applications send their requests through it to the providers and local
engines you connect. ixway records who used which model, for what, and at what
cost. These pages are for homelab operators, small teams on a shared host, and
developers pointing a client at the gateway.

{: diagram="ixway-at-a-glance" alt="Clients send requests through ixway to providers and local engines; ixway records usage and cost"}

> #### Which version these pages describe {: .info}
>
> The quickstarts install the newest published release. These pages can be a
> little ahead of it; the [changelog](../../CHANGELOG.md) lists what is not
> released yet. In your installation, **Docs** in the header matches the
> version you run.

## Choose your path {: #choose-your-path}

| You want to | Start with |
|---|---|
| Run ixway on your own machine | [Quickstart: homelab](quickstart-homelab.md) |
| Run ixway on one host for a small team | [Quickstart: small team](quickstart-team.md) |
| Point a coding agent, SDK or app at the gateway | [Connect your tools](connect-your-tools.md) and [Integrate with ixway](integrate.md) |
| Understand what happens to a request | [How ixway works](how-ixway-works.md) |
| Understand how settings fit together | [How ixway is configured](how-ixway-is-configured.md) |
| Look up a setting or environment variable | [Settings reference](settings-reference.md) and [environment variables](environment-variables.md) |
