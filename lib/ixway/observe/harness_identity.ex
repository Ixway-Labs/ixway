defmodule Ixway.Observe.HarnessIdentity do
  @moduledoc """
  The package identity of each harness `Ixway.Observe.Harness` recognises,
  so a bill of materials can name it in a form advisory databases match:
  package URLs per distribution channel, the CPE vendor and product where NVD
  uses one, and the producer.

  No maintained external dataset maps a coding agent to its package identity,
  so Ixway holds this minimal map "for now". It holds no licences, homepages,
  latest versions or vulnerability data: a consumer resolves those from the
  identifier. Rows were checked against npm, PyPI, Hex, the VS Code
  Marketplace, the package-url type list and NVD on 2026-12-01.

  ## Versions

  A harness's version in the bill is the release in its verified user agent
  (`Ixway.Observe.Harness`). Distribution channels number releases
  differently (Codex's CLI on npm is 0.x, its VS Code extension 26.x), so a
  versioned package URL is written only for the channel whose numbering the
  user agent carries (`versioned: true`), and a CPE carries a version only
  when NVD's entries for it follow that same numbering. Otherwise the
  identifier is unversioned. Nothing is guessed.

  The first package is the one a bill names as the component's `purl`; the
  rest are listed beside it.
  """

  @source "ixway harness identity map, checked 2026-12-01"

  @typedoc "A distribution channel's package coordinates (package-url type, namespace, name)."
  @type package :: %{
          required(:type) => String.t(),
          required(:namespace) => String.t() | nil,
          required(:name) => String.t(),
          optional(:versioned) => boolean()
        }

  @type entry ::
          %{
            packages: [package()],
            cpe: {vendor :: String.t(), product :: String.t()} | nil,
            cpe_versioned: boolean(),
            producer: String.t() | nil,
            note: String.t() | nil
          }
          | :none

  # Keyed by the stored harness name. Every name `Harness.names/0` returns
  # has an entry or an explicit `:none` (the test holds it).
  @identities %{
    "claude_code" => %{
      packages: [
        %{type: "npm", namespace: "@anthropic-ai", name: "claude-code", versioned: true},
        %{type: "vscode-extension", namespace: "anthropic", name: "claude-code"}
      ],
      cpe: {"anthropic", "claude_code"},
      cpe_versioned: true,
      producer: "Anthropic",
      note: nil
    },
    "codex" => %{
      packages: [
        %{type: "npm", namespace: "@openai", name: "codex", versioned: true},
        %{type: "vscode-extension", namespace: "openai", name: "chatgpt"}
      ],
      cpe: nil,
      cpe_versioned: false,
      producer: "OpenAI",
      note: "the VS Code extension numbers its releases differently from the CLI"
    },
    "cursor" => %{
      packages: [],
      cpe: {"anysphere", "cursor"},
      cpe_versioned: false,
      producer: "Anysphere",
      note: "distributed only as a vendor download"
    },
    "opencode" => %{
      packages: [
        %{type: "npm", namespace: nil, name: "opencode-ai"},
        %{type: "npm", namespace: "@opencode", name: "cli"}
      ],
      cpe: {"anoma", "opencode"},
      cpe_versioned: false,
      producer: "Anomaly",
      note:
        "published as opencode-ai, where advisories are filed, and since 2026-09 also as " <>
          "@opencode/cli on a separate version line"
    },
    "pi" => %{
      packages: [
        %{type: "npm", namespace: "@earendil-works", name: "pi-coding-agent"},
        %{type: "npm", namespace: "@mariozechner", name: "pi-coding-agent"}
      ],
      cpe: nil,
      cpe_versioned: false,
      producer: nil,
      note: "the second package is its former, deprecated name"
    },
    "lemieux" => %{
      packages: [%{type: "hex", namespace: nil, name: "lemieux"}],
      cpe: nil,
      cpe_versioned: false,
      producer: nil,
      note: nil
    },
    "aider" => %{
      packages: [%{type: "pypi", namespace: nil, name: "aider-chat"}],
      cpe: nil,
      cpe_versioned: false,
      producer: "Aider-AI",
      note: nil
    },
    "cline" => %{
      packages: [
        %{type: "vscode-extension", namespace: "saoudrizwan", name: "claude-dev"},
        %{type: "npm", namespace: nil, name: "cline"}
      ],
      cpe: {"cline", "cline"},
      cpe_versioned: false,
      producer: "Cline Bot Inc.",
      note: "the extension (4.x) and the npm CLI (3.x) are separate version lines"
    },
    "roo_code" => %{
      packages: [
        %{
          type: "vscode-extension",
          namespace: "rooveterinaryinc",
          name: "roo-cline",
          versioned: true
        }
      ],
      cpe: {"roocode", "roo_code"},
      cpe_versioned: true,
      producer: "Roo Code",
      note: "its repository was archived in 2026-05"
    },
    "kilo_code" => %{
      packages: [
        %{type: "npm", namespace: "@kilocode", name: "cli", versioned: true},
        %{type: "vscode-extension", namespace: "kilocode", name: "kilo-code"}
      ],
      cpe: {"kilo", "kilo_code_cli"},
      cpe_versioned: true,
      producer: "Kilo-Org",
      note: nil
    },
    "continue" => %{
      packages: [
        %{type: "vscode-extension", namespace: "continue", name: "continue"},
        %{type: "npm", namespace: "@continuedev", name: "cli"}
      ],
      cpe: nil,
      cpe_versioned: false,
      producer: "Continue Dev",
      note: "the extension and the npm CLI are separate version lines"
    },
    "zed" => %{
      packages: [],
      cpe: {"zed", "zed"},
      cpe_versioned: true,
      producer: "Zed Industries",
      note: "no registry package; the crates.io crate named zed is unrelated"
    },
    "goose" => %{
      packages: [%{type: "brew", namespace: nil, name: "block-goose-cli"}],
      cpe: nil,
      cpe_versioned: false,
      producer: "Block / AAIF",
      note: "the Homebrew formula named goose and the PyPI package goose are unrelated"
    },
    "copilot_vscode" => %{
      packages: [%{type: "vscode-extension", namespace: "github", name: "copilot-chat"}],
      cpe: {"microsoft", "github_copilot_chat"},
      cpe_versioned: false,
      producer: "GitHub",
      note: nil
    },
    "copilot_cli" => %{
      packages: [%{type: "npm", namespace: "@github", name: "copilot"}],
      cpe: {"github", "copilot-cli"},
      cpe_versioned: false,
      producer: "GitHub",
      note: "the Homebrew formula named copilot is AWS Copilot, unrelated"
    },
    "crush" => %{
      packages: [%{type: "npm", namespace: "@charmland", name: "crush"}],
      cpe: nil,
      cpe_versioned: false,
      producer: "Charm",
      note: nil
    },
    "droid" => %{
      packages: [%{type: "npm", namespace: "@factory", name: "cli"}],
      cpe: nil,
      cpe_versioned: false,
      producer: "Factory",
      note: nil
    },
    "qwen_code" => %{
      packages: [
        %{type: "npm", namespace: "@qwen-code", name: "qwen-code", versioned: true}
      ],
      cpe: nil,
      cpe_versioned: false,
      producer: "Alibaba Qwen",
      note: nil
    },
    "junie" => %{
      packages: [
        %{type: "npm", namespace: "@jetbrains", name: "junie"},
        %{type: "npm", namespace: "@jetbrains", name: "junie-cli"}
      ],
      cpe: {"jetbrains", "junie"},
      cpe_versioned: false,
      producer: "JetBrains",
      note: "also a JetBrains plugin (org.jetbrains.junie), for which no package URL type exists"
    },
    "oh_my_pi" => %{
      packages: [
        %{type: "npm", namespace: "@oh-my-pi", name: "pi-coding-agent", versioned: true}
      ],
      cpe: nil,
      cpe_versioned: false,
      producer: "Stencil Labs",
      note: nil
    },
    "gemini_cli" => %{
      packages: [%{type: "npm", namespace: "@google", name: "gemini-cli", versioned: true}],
      cpe: nil,
      cpe_versioned: false,
      producer: "Google",
      note: nil
    },
    # Traffic no rule could place: no product to name.
    "other" => :none
  }

  @doc "Every harness name the map answers for, entry or `:none`."
  @spec names() :: [String.t()]
  def names, do: @identities |> Map.keys() |> Enum.sort()

  @doc "The entry for a stored harness name, `:none`, or `nil` when the map has no row."
  @spec entry(String.t()) :: entry() | nil
  def entry(name), do: Map.get(@identities, name)

  @doc "Where the identity came from, as a bill states it."
  @spec source() :: String.t()
  def source, do: @source

  @doc """
  What a bill says of a harness observed at `version` (or `nil`): the
  component's package URL, every channel's unversioned package URL, the CPE,
  the producer and a note, or `nil` when the map names nothing for it.
  """
  @spec identify(String.t(), String.t() | nil) :: map() | nil
  def identify(name, version) do
    case entry(name) do
      %{} = entry ->
        %{
          purl: primary_purl(entry.packages, version),
          purls: Enum.map(entry.packages, &purl(&1, nil)),
          cpe: cpe(entry, version),
          producer: entry.producer,
          note: entry.note
        }

      _none ->
        nil
    end
  end

  defp primary_purl([], _version), do: nil
  defp primary_purl([first | _], version), do: purl(first, if(first[:versioned], do: version))

  @doc "A package URL for a channel, versioned only when `version` is given."
  @spec purl(package(), String.t() | nil) :: String.t()
  def purl(%{type: type, name: name} = package, version) do
    namespace =
      case package.namespace do
        nil -> ""
        ns -> URI.encode(ns, &URI.char_unreserved?/1) <> "/"
      end

    "pkg:#{type}/#{namespace}#{URI.encode(name, &URI.char_unreserved?/1)}" <>
      if(version, do: "@" <> URI.encode(version, &URI.char_unreserved?/1), else: "")
  end

  defp cpe(%{cpe: nil}, _version), do: nil

  defp cpe(%{cpe: {vendor, product}, cpe_versioned: versioned?}, version) do
    v = if versioned? and is_binary(version), do: version, else: "*"
    "cpe:2.3:a:#{vendor}:#{product}:#{v}:*:*:*:*:*:*:*"
  end
end
