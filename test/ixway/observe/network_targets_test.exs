defmodule Ixway.Observe.NetworkTargetsTest do
  @moduledoc """
  The destinations a tool call states, read from real harness call shapes
  and adversarial commands. The property that matters most is negative:
  nothing past the host — path, query, userinfo, a token — is ever kept.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.NetworkTargets
  alias Ixway.Observe.NetworkTargets.{Address, Shell}

  defp use_block(name, input),
    do: %{"type" => "tool_use", "id" => "t1", "name" => name, "input" => input}

  defp targets(name, input), do: NetworkTargets.of_block("tool_use", use_block(name, input)) || []

  defp bash(command), do: targets("Bash", %{"command" => command})

  defp hosts(targets), do: Enum.map(targets, & &1.host)

  describe "structured web tools" do
    test "Claude Code WebFetch keeps the host, never the path or query" do
      assert [target] =
               targets("WebFetch", %{
                 "url" => "https://docs.example.com/guide?token=s3cret#x",
                 "prompt" => "summarize"
               })

      assert target == %{
               category: "web_fetch",
               host: "docs.example.com",
               port: nil,
               scheme: "https",
               executed_by: "agent",
               confidence: "exact",
               via: "WebFetch"
             }
    end

    test "Claude Code WebSearch is a provider search with no host" do
      assert [%{category: "web_search", host: nil, executed_by: "provider", via: "WebSearch"}] =
               targets("WebSearch", %{"query" => "elixir ecto lateral join"})
    end

    test "OpenCode webfetch and websearch run from the agent's machine" do
      assert [%{host: "hexdocs.pm", executed_by: "agent", via: "webfetch"}] =
               targets("webfetch", %{"url" => "https://hexdocs.pm/ecto", "format" => "markdown"})

      assert [%{category: "web_search", executed_by: "agent"}] =
               targets("websearch", %{"query" => "q"})
    end

    test "Gemini CLI web_fetch reads the URLs in its prompt; google_web_search is the provider's" do
      targets =
        targets("web_fetch", %{
          "prompt" => "Compare https://a.example.org/x and http://b.example.net:8080/y please"
        })

      assert [
               %{host: "a.example.org", executed_by: "provider"},
               %{host: "b.example.net", port: 8080}
             ] =
               targets

      assert [%{executed_by: "provider", via: "google_web_search"}] =
               targets("google_web_search", %{"query" => "q"})
    end

    test "Cline's web_fetch states a url and runs locally" do
      assert [%{host: "example.com", executed_by: "agent"}] =
               targets("web_fetch", %{"url" => "https://example.com"})
    end

    test "Copilot fetch_webpage reads every url" do
      assert ["a.example.com", "b.example.com"] =
               hosts(
                 targets("fetch_webpage", %{
                   "urls" => ["https://a.example.com", "https://b.example.com/p"],
                   "query" => "q"
                 })
               )
    end

    test "browser launches and MCP browser navigation" do
      assert [%{category: "browser", host: "localhost", port: 3000, executed_by: "agent"}] =
               targets("browser_action", %{"action" => "launch", "url" => "http://localhost:3000"})

      assert [
               %{
                 category: "browser",
                 host: "app.example.com",
                 executed_by: "mcp_server",
                 via: "browser_navigate"
               }
             ] =
               targets("mcp__playwright__browser_navigate", %{
                 "url" => "https://app.example.com/login"
               })

      assert [%{host: "example.com", via: "navigate"}] =
               targets("mcp__claude-in-chrome__navigate", %{"url" => "example.com", "tabId" => 1})

      assert [%{category: "web_fetch", executed_by: "mcp_server"}] =
               targets("mcp__fetch__fetch", %{"url" => "https://example.com"})

      assert [] = targets("mcp__github__create_issue", %{"url" => "https://github.com"})
    end

    test "Anthropic server tools are executed by the provider" do
      assert [%{category: "web_search", executed_by: "provider", host: nil}] =
               NetworkTargets.of_block("server_tool_use", %{
                 "type" => "server_tool_use",
                 "id" => "srvtoolu_1",
                 "name" => "web_search",
                 "input" => %{"query" => "q"}
               })

      assert [%{category: "web_fetch", host: "example.com", executed_by: "provider"}] =
               NetworkTargets.of_block("server_tool_use", %{
                 "type" => "server_tool_use",
                 "id" => "srvtoolu_2",
                 "name" => "web_fetch",
                 "input" => %{"url" => "https://example.com/article"}
               })

      assert nil ==
               NetworkTargets.of_block("server_tool_use", %{
                 "name" => "code_execution",
                 "input" => %{"code" => "print(1)"}
               })
    end

    test "OpenAI hosted web search keeps opened pages' hosts and never the query or pattern" do
      search = fn action ->
        NetworkTargets.of_block("web_search_call", %{
          "type" => "web_search_call",
          "id" => "ws",
          "action" => action
        })
      end

      assert [%{category: "web_search", host: nil, executed_by: "provider", via: "web_search"}] =
               search.(%{"type" => "search", "query" => "private plans"})

      assert [
               %{
                 category: "web_fetch",
                 host: "example.com",
                 executed_by: "provider",
                 confidence: "exact"
               }
             ] =
               search.(%{"type" => "open_page", "url" => "https://example.com/p?token=t"})

      assert [%{host: "example.org"}] =
               search.(%{
                 "type" => "find_in_page",
                 "url" => "https://example.org",
                 "pattern" => "needle"
               })

      assert [%{host: "example.org"}] =
               search.(%{"type" => "find", "url" => "https://example.org", "pattern" => "needle"})

      assert nil == search.(%{"type" => "other"})

      column =
        NetworkTargets.column("web_search_call", %{
          "type" => "web_search_call",
          "action" => %{"type" => "find", "url" => "https://example.org/x", "pattern" => "needle"}
        })

      refute Jason.encode!(column) =~ "needle"
    end

    test "a tool that reaches no network states nothing" do
      assert nil ==
               NetworkTargets.of_block(
                 "tool_use",
                 use_block("Read", %{"file_path" => "/etc/hosts"})
               )

      assert nil == NetworkTargets.of_block("text", %{"text" => "curl https://example.com"})
    end
  end

  describe "credentials never survive" do
    test "userinfo, query tokens and headers are dropped by construction" do
      command =
        ~s(curl -H "Authorization: Bearer sk-live-123" https://admin:hunter2@api.example.com:8443/v1/keys?api_key=abc123)

      [target] = bash(command)
      assert %{host: "api.example.com", port: 8443, scheme: "https", category: "http"} = target

      encoded =
        Jason.encode!(
          NetworkTargets.column("tool_use", use_block("Bash", %{"command" => command}))
        )

      for secret <- ~w(sk-live-123 hunter2 admin abc123 api_key keys Bearer) do
        refute encoded =~ secret, "#{secret} leaked into #{encoded}"
      end
    end

    test "a database URI keeps only its host" do
      [target] = bash("psql postgres://app:pa55w0rd@db.internal:5433/prod -c 'select 1'")
      assert %{host: "db.internal", port: 5433, category: "database", scheme: "postgres"} = target
      refute Jason.encode!(target) =~ "pa55w0rd"
    end
  end

  describe "shell commands" do
    test "curl, wget and HTTPie in chains and pipes" do
      command = """
      cd /repo && curl -fsSL -o out.json "https://api.github.com/repos/o/r" | jq . ; \\
        wget -qO- http://mirror.example.org/file.tgz || http POST :4000/api/x name=y
      """

      assert ["api.github.com", "mirror.example.org", "localhost"] = hosts(bash(command))
    end

    test "curl's option values are not destinations" do
      assert ["example.com"] =
               hosts(
                 bash(
                   ~s(curl -X POST -H 'Host: other.example' -d @body.json -o result.txt example.com/api)
                 )
               )

      assert [%{host: "localhost", port: 4000, scheme: "http"}] =
               bash("curl localhost:4000/health")
    end

    test "a destination built from variables is dynamic, not guessed" do
      assert [%{host: nil, confidence: "dynamic", via: "curl"}] =
               bash(~s(curl -s "$API_URL/v1/models"))

      assert [%{host: nil, confidence: "dynamic"}] = bash("curl https://${HOST}/x")
      assert [%{host: "localhost", port: nil}] = bash("curl http://localhost:$PORT/x")
    end

    test "ssh destinations, ports, options and jump hosts" do
      assert [%{category: "remote_shell", host: "prod-1.example.net", port: 2222, scheme: "ssh"}] =
               bash(
                 ~s(ssh -i ~/.ssh/id -p 2222 deploy@prod-1.example.net "sudo systemctl restart app")
               )

      assert [%{host: "10.0.0.5", port: 2200}] =
               bash("ssh -o Port=2200 -o StrictHostKeyChecking=no 10.0.0.5 uptime")

      assert ["inner.internal", "bastion.example.com"] =
               hosts(bash("ssh -J ops@bastion.example.com inner.internal"))

      assert [%{host: "host.example.com", port: 2022}] =
               bash("ssh ssh://me@host.example.com:2022")
    end

    test "the remote command of ssh is not read as local commands" do
      assert ["box.example.com"] =
               hosts(bash(~s(ssh box.example.com 'curl https://internal.example/x')))
    end

    test "scp, sftp and rsync locations" do
      assert [%{category: "file_transfer", host: "files.example.com", port: 2222}] =
               bash("scp -P 2222 ./build.tgz me@files.example.com:/srv/")

      assert ["backup.example.com"] =
               hosts(bash("rsync -avz --exclude node_modules ./ backup.example.com:/data/"))

      assert ["mirror.example.org"] =
               hosts(bash("rsync -a rsync://mirror.example.org/pub/ ./pub/"))

      assert [] = bash("rsync -a ./src/ ./dst/")
    end

    test "git remotes in every spelling; a configured remote is implied" do
      assert [%{category: "vcs", host: "github.com", scheme: "ssh", via: "git"}] =
               bash("git clone --depth 1 git@github.com:org/repo.git")

      assert [%{host: "gitlab.example.com", scheme: "https"}] =
               bash("git -C /tmp clone https://oauth2:glpat-xyz@gitlab.example.com/g/p.git dest")

      assert [%{host: nil, confidence: "implied"}] = bash("git push -u origin main")
      assert [%{host: nil, confidence: "implied"}] = bash("git pull")
      assert [] = bash("git status && git commit -m 'curl example.com'")
      assert [] = bash("git clone ./local-mirror copy")
    end

    test "forges, registries and containers" do
      assert [%{host: "api.github.com", confidence: "implied", via: "gh"}] =
               bash("gh pr create --fill")

      assert [] = bash("gh --version")

      assert [%{category: "package_registry", host: "registry.npmjs.org", confidence: "implied"}] =
               bash("npm ci")

      assert [%{host: "npm.internal.example", confidence: "parsed"}] =
               bash("npm install --registry=https://npm.internal.example/ left-pad")

      assert [] = bash("npm run test")
      assert [%{host: "pypi.org"}] = bash("python3 -m pip install -r requirements.txt")

      assert [%{host: "pypi.example.com"}] =
               bash("pip install -i https://pypi.example.com/simple pkg")

      assert [%{host: "hex.pm"}] = bash("mix deps.get")
      assert [] = bash("mix test")
      assert [%{host: "proxy.golang.org"}] = bash("go get example.com/mod@latest")
      assert [] = bash("go mod init example.com/x")
      assert [%{host: nil, via: "apt-get"}] = bash("sudo apt-get install -y jq")

      assert [%{category: "container_registry", host: "ghcr.io"}] =
               bash("docker pull ghcr.io/org/app:1.2")

      assert [%{host: "localhost", port: 5000}] = bash("docker push localhost:5000/app")
      assert [%{host: "docker.io", confidence: "implied"}] = bash("podman pull nginx:latest")
      assert [] = bash("docker ps")
    end

    test "cloud CLIs name no host unless the command does" do
      assert [%{category: "cloud_cli", host: nil, confidence: "implied", via: "kubectl"}] =
               bash("kubectl -n prod get pods")

      assert [] = bash("kubectl config use-context prod")

      assert [%{host: "localhost", port: 4566}] =
               bash("aws --endpoint-url http://localhost:4566 s3 ls")

      assert [%{category: "package_registry", host: "registry.terraform.io"}] =
               bash("terraform init")
    end

    test "databases and probes" do
      assert [%{host: "db.example.com", port: 6543}] =
               bash("psql -h db.example.com -p 6543 -U app")

      assert [] = bash("psql -d app")

      assert [%{host: "mysql.internal", port: 3307}] =
               bash("mysql -u root -p -h mysql.internal -P 3307")

      assert [%{host: "cache.internal"}] = bash("redis-cli -h cache.internal ping")
      assert [%{host: "db.internal"}] = bash(~s(psql "host=db.internal port=5432 dbname=app"))

      assert [%{category: "network_probe", host: "example.com"}] = bash("ping -c 3 example.com")
      assert [%{host: "10.1.2.3", port: 443}] = bash("nc -zv 10.1.2.3 443")
      assert [] = bash("nc -l 8080")
      assert ["1.1.1.1", "example.com"] = hosts(bash("dig @1.1.1.1 +short example.com AAAA"))
    end

    test "wrappers, assignments, subshells and substitutions" do
      assert ["a.example.com"] =
               hosts(bash("sudo -u deploy env FOO=1 timeout 30 curl https://a.example.com"))

      assert ["b.example.com"] = hosts(bash("HTTPS_PROXY= nohup wget https://b.example.com &"))
      assert ["c.example.com"] = hosts(bash(~s{echo "$(curl -s https://c.example.com/ip)"}))
      assert ["d.example.com"] = hosts(bash("(cd x && curl https://d.example.com)"))
      assert ["e.example.com"] = hosts(bash("bash -lc 'curl https://e.example.com'"))

      assert ["f.example.com"] =
               hosts(bash("for i in 1 2; do curl https://f.example.com/$i; done"))
    end

    test "heredoc bodies, comments and redirect targets are not commands" do
      command = """
      cat > notes.md <<'EOF'
      curl https://not-run.example.com
      EOF
      # curl https://comment.example.com
      echo done > curl
      curl https://after.example.com
      """

      assert ["after.example.com"] = hosts(bash(command))
    end

    test "Codex shell shapes and code-mode programs" do
      assert ["api.example.com"] =
               hosts(
                 targets("shell", %{"command" => ["bash", "-lc", "curl https://api.example.com"]})
               )

      assert ["api.example.com"] =
               hosts(targets("exec_command", %{"cmd" => "curl https://api.example.com"}))

      program =
        ~s|const r = await tools.exec_command({cmd: "git clone git@github.com:o/r.git"});\ntext(r.output);|

      assert ["github.com"] = hosts(targets("exec", program))
    end

    test "PowerShell web cmdlets" do
      assert ["example.com"] =
               hosts(
                 targets("PowerShell", %{
                   "command" => "Invoke-WebRequest -Uri https://example.com/x -OutFile x"
                 })
               )
    end

    test "env-var destinations in every reader stay unnamed" do
      assert [%{category: "remote_shell", host: nil, confidence: "dynamic"}] =
               bash(~s(ssh "$TARGET" uptime))

      assert [%{category: "vcs", host: nil, confidence: "dynamic"}] =
               bash(~s(git clone "$REPO_URL"))

      assert [%{category: "container_registry", confidence: "dynamic"}] =
               bash("docker pull $IMAGE")

      assert [%{host: "::1", port: 8080}] = bash("curl 'http://[::1]:8080/x'")
    end

    test "a quoted argument is one word, whatever it contains" do
      assert [] = bash(~s(echo "curl https://quoted.example.com && ssh box.example.com"))
      assert [] = bash(~s(grep -r 'git@github.com:' .))
    end

    test "duplicate destinations in one call fold" do
      assert [%{host: "example.com"}] =
               bash("curl https://example.com/a && curl https://example.com/b")
    end

    test "adversarial input stays bounded and total" do
      assert [] = bash(String.duplicate("(", 10_000))
      assert [] = bash(String.duplicate("$(", 5_000))
      assert is_list(bash(String.duplicate("curl a.example.com ", 10_000)))
      assert length(bash(Enum.map_join(1..100, " ; ", &"curl https://h#{&1}.example.com"))) == 32
      assert [] = bash(<<"curl ", 0xFF, 0xFE, ".com">>)
      assert [] = bash("curl 'unterminated")
    end
  end

  describe "address" do
    test "hosts are validated and lowercased" do
      assert {:ok, %{host: "example.com"}} = Address.url("HTTPS://Example.COM./x")
      assert {:ok, %{host: "::1", port: 8080}} = Address.url("http://[::1]:8080/")
      assert :error = Address.url("https://exa mple.com")
      assert :dynamic = Address.url("https://$HOST")
      assert :error = Address.loose("README.md", "http")
      assert :error = Address.loose("./build/out", "http")
    end

    test "scope places hosts" do
      assert "loopback" = Address.scope("localhost")
      assert "loopback" = Address.scope("127.0.0.1")
      assert "private" = Address.scope("10.0.0.5")
      assert "private" = Address.scope("db.internal")
      assert "private" = Address.scope("buildbox")
      assert "public" = Address.scope("api.github.com")
      assert "unknown" = Address.scope(nil)
    end
  end

  describe "shell lexer" do
    test "splits chains and keeps quoted words whole" do
      assert [["echo", "a b"], ["grep", "x"]] = Shell.commands(~s(echo "a b" | grep x))
      assert [["curl", "x"]] = Shell.commands("FOO=bar curl x")
      assert [["curl", "x"]] = Shell.commands("curl x 2>&1")
    end
  end

  test "the stored column marks a scanned use block even when it states nothing" do
    column =
      NetworkTargets.column(
        "tool_use",
        use_block("Bash", %{"command" => "curl https://example.com"})
      )

    assert NetworkTargets.column_version(column) == NetworkTargets.version()
    assert %{"targets" => [%{"host" => "example.com"}]} = column

    assert %{"targets" => []} =
             NetworkTargets.column("tool_use", use_block("Read", %{"file_path" => "x"}))

    assert NetworkTargets.column("text", %{"text" => "curl https://example.com"}) == nil
  end
end
