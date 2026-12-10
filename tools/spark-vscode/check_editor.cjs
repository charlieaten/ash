const assert = require("node:assert/strict");
const {spawn, spawnSync} = require("node:child_process");
const fs = require("node:fs/promises");
const net = require("node:net");
const os = require("node:os");
const path = require("node:path");
const {setTimeout: delay} = require("node:timers/promises");

async function until(read, description, timeout = 30000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const result = await read();
    if (result) return result;
    await delay(200);
  }
  throw new Error("Timed out waiting for " + description);
}

async function checkRenderer(port) {
  const target = await until(async () => {
    const response = await fetch("http://127.0.0.1:" + port + "/json/list").catch(() => null);
    if (!response?.ok) return null;
    const targets = await response.json();
    return targets.find(target => target.type === "page" && target.url.includes("workbench"));
  }, "the editor window's local debugger");
  const socket = new WebSocket(target.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    socket.addEventListener("open", resolve, {once: true});
    socket.addEventListener("error", reject, {once: true});
  });

  try {
    const expression = `Array.from(document.querySelectorAll(".view-lines"), editor =>
      Array.from(editor.querySelectorAll(".view-line"), line => ({
        text: line.textContent.replaceAll(String.fromCharCode(160), " "),
        tokens: Array.from(line.querySelectorAll('span[class*="mtk"]'), span => ({
          value: span.textContent.replaceAll(String.fromCharCode(160), " ").trim(),
          color: getComputedStyle(span).color
        }))
      }))).find(rows => rows.some(row => row.text.includes("resource EditorSmoke.Highlight do")))`;
    const rows = await until(async () => {
      const result = await new Promise((resolve, reject) => {
        socket.addEventListener("message", event => {
          const message = JSON.parse(event.data);
          if (message.error || message.result?.exceptionDetails) reject(message);
          else resolve(message.result?.result.value);
        }, {once: true});
        socket.send(JSON.stringify({id: 1, method: "Runtime.evaluate", params: {
          expression, returnByValue: true
        }}));
      });
      return result?.some(row => row.text.includes("resource EditorSmoke.Highlight do") &&
        row.tokens.some(token => token.value === "do")) &&
        result.some(row => row.tokens.some(token => token.value.includes("Spark test string"))) &&
        result;
    }, "rendered Spark tokens");

    const outer = rows.find(row => row.text.includes("resource EditorSmoke.Highlight do"));
    const inner = rows.find(row => row.text.includes("attributes do"));
    const ends = rows.filter(row => row.text.trim() === "end");
    const string = rows.find(row => row.text.includes("Spark test string"));
    const color = (row, text) => row.tokens.find(token => token.value.includes(text))?.color;
    const outerDo = outer.tokens.find(token => token.value === "do")?.color;
    const innerDo = inner.tokens.find(token => token.value === "do")?.color;

    assert(outerDo && innerDo && ends.length === 2 && color(string, "Spark test string"),
      JSON.stringify(rows));
    assert.equal(outerDo, color(ends[1], "end"));
    assert.equal(innerDo, color(ends[0], "end"));
    assert.notEqual(outerDo, innerDo);
    assert.notEqual(outerDo, color(string, "Spark test string"));
  } finally {
    socket.close();
  }
}

async function debuggerPort() {
  const server = net.createServer();
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const {port} = server.address();
  await new Promise(resolve => server.close(resolve));
  return port;
}

async function run() {
  const [editor, cli, vsix, mode] = process.argv.slice(2);
  assert(editor && cli && vsix && (!mode || mode === "--tokenizer"),
    "Usage: node check_editor.cjs <editor executable> <editor CLI> <VSIX> [--tokenizer]");
  const packaged = /^ash-spark-([\d.]+)\.vsix$/.exec(path.basename(vsix));
  assert(packaged, "Expected a versioned Ash Spark VSIX");

  const root = await fs.mkdtemp(path.join(os.tmpdir(), "ash-spark-editor-"));
  const project = process.cwd();
  const temporary = path.join(project, "tmp");
  await fs.mkdir(temporary, {recursive: true});
  const workspace = await fs.mkdtemp(path.join(temporary, "editor-smoke-"));
  const workspaceFile = path.join(root, "smoke.code-workspace");
  const otherFolder = path.join(root, "other");
  const profile = path.join(root, "profile");
  const extensions = path.join(root, "extensions");
  const host = path.join(root, "host");
  const result = path.join(root, "result.json");
  const release = path.join(root, "release");
  let child;
  let exit;
  let output = "";

  try {
    const mix = spawnSync("/bin/sh", ["-c", "command -v mix"], {encoding: "utf8"});
    assert.equal(mix.status, 0, "Mix must be on PATH to run the editor test");
    await fs.mkdir(otherFolder);
    await fs.mkdir(path.join(workspace, ".vscode"));
    await fs.writeFile(path.join(workspace, ".vscode", "settings.json"), JSON.stringify({
      "ashSpark.mixPath": mix.stdout.trim()
    }));
    await fs.writeFile(workspaceFile, JSON.stringify({folders: [{path: workspace}, {path: otherFolder}]}));
    await fs.mkdir(path.join(profile, "User"), {recursive: true});
    await fs.writeFile(path.join(profile, "User", "settings.json"), JSON.stringify({
      "security.workspace.trust.enabled": false,
      "workbench.startupEditor": "none",
      "update.mode": "none",
      "telemetry.telemetryLevel": "off",
      "editor.semanticHighlighting.enabled": false,
      "workbench.colorTheme": "Dark Modern",
      "editor.colorDecorators": false,
      "ashSpark.mixPath": path.join(root, "missing-mix"),
      "window.restoreWindows": "none"
    }));
    await fs.mkdir(host);
    await fs.writeFile(path.join(host, "package.json"), JSON.stringify({
      name: "ash-spark-editor-test", publisher: "local-test", version: "0.0.1",
      engines: {vscode: "^1.80.0"}
    }));
    await fs.copyFile(path.join(__dirname, "check_editor_host.cjs"), path.join(host, "run.cjs"));
    await fs.writeFile(path.join(host, "probe.json"), JSON.stringify({
      workspace, extensions, version: packaged[1], result, release
    }));
    await fs.writeFile(path.join(workspace, "build.spark"), [
      "spark 1", "resource EditorSmoke.Prepared do", "  domain EditorSmoke", "  storage ets",
      "  attributes do", "    uuid_primary_key :id", '    attribute :title, :string, public?: true, description: "Title shown in the feed."',
      "    attribute :subtitle, :string, public?: true", "    attribute :trim_blanks, :boolean", "  end",
      "  actions do", "    read :list do", "      primary? true", "      argument :page, :integer",
      "      prepare build(limt: 1, select: [:title], deselect: [:subtitle], sort: [:title], load: [:title])",
      '      prepare build(sort_input: "title,-subtitle,title")',
      '      prepare build(calculate: {:heading, :string, concat([:title, :subtitle], " - ")})',
      "    end",
      "    read :lookup do",
      "      get_by [:title, :trim_blanks]",
      '      filter expr(string_split(title, " ", trim?: arg(:trim_blanks)) != [])',
      "    end", "  end",
      "  calculations do",
      '    calculate :words, {:array, :string}, expr(string_split(title, " ", trim?: true))',
      '    calculate :typed_words, {:array, :string}, expr(string_split(title, " ", trim?: arg(:keep))) do',
      "      argument :keep, :boolean",
      "      argument :contents, :string",
      "    end",
      "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "pipeline_fragment.spark"), [
      "spark 1", "fragment EditorSmoke.PipelineDefaults for resource do",
      "  @selected_pipeline :foobar", "  pipelines do",
      '    pipeline :fragment, description: "Normalize input from the attached fragment."',
      "  end", "  actions do", "    create :via_fragment do", "      pipe_through :foobar",
      "    end", "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "pipeline.spark"), [
      "spark 1", "resource EditorSmoke.Pipelines do", "  domain EditorSmoke", "  storage mnesia",
      "  attributes do", "    uuid_primary_key :id", "    attribute :version, :integer", "  end",
      "  pipelines do", "    pipeline :test do", "      change increment(:version)", "    end",
      "    pipeline :foobar do", '      description "The resource pipeline."',
      "      change increment(:version)", "    end",
      '    pipeline :fragment, description: "The local declaration."', "  end",
      "  use_options fragments: [EditorSmoke.PipelineDefaults]",
      "  actions do", "    create :test do", "      argument :guard_field, :string",
      "      argument :confirmation, :string", "      validate confirm(:guard_field, :confirmation)",
      "      pipe_through [:test, :fragment]", "      validate present([:version])",
      "      validate present(:version), where: all([present(:version), absent(:guard_field)])",
      "    end",
      "    read :search do", "      argument :search_term, :string",
      "      validate present(:search_term)", "    end", "  end",
      "  validations do", "    validate absent(:search_term), on: :read", "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "relationship_reads.spark"), [
      "spark 1", "resource EditorSmoke.ReadPost do", "  domain EditorSmoke", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  relationships do",
      "    has_many :comments, EditorSmoke.ReadComment do",
      "      read_action :recnt", "      read_action_arguments %{minimun: 4, enabled?: false}", "    end",
      "    has_many :forwarded_comments, EditorSmoke.ReadComment, through: [:comments]",
      "    has_many :recent_comments, EditorSmoke.ReadComment do",
      "      through [:forwarded_comments]", "      read_action_arguments %{minimumm: 2}", "    end",
      "    has_one :physical_owner, __MODULE__, no_attributes?: true",
      "    has_one :relay_owner, __MODULE__, through: [:circular_owner]",
      "    has_one :circular_owner, __MODULE__ do",
      "      through [:circular_owner]", "    end",
      "  end", "end",
      "resource EditorSmoke.ReadComment do", "  domain EditorSmoke", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  relationships do belongs_to :read_post, EditorSmoke.ReadPost end",
      "  actions do", "    defaults [:read, :create]", "    read :recent do",
      "      argument :minimum, :integer, allow_nil?: false", "      argument :enabled?, :boolean",
      "    end", "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "signal_mappings.spark"), [
      "spark 1", "signals EditorSmoke.MappingEvents do",
      "  signals do", "    signal :renamed do",
      '      description "Published when a title changes."',
      '      argument :title, :string, description: "The title after the rename."',
      '      argument :old_title, :string, description: "The title before the rename."',
      '      argument :"display-title", :string, description: "The title as displayed."',
      "      argument :attempts, :integer",
      "      argument :confirmed?, :boolean",
      "    end", "  end", "end",
      "typed_struct EditorSmoke.MappingResult do",
      "  typed_struct do",
      '    field :headline, :string, description: "Headline returned by the action."',
      "  end", "end",
      "resource EditorSmoke.MappingSource do", "  domain EditorSmoke", "  storage ets",
      "  attributes do", "    uuid_primary_key :id",
      '    attribute :title, :string, public?: true, description: "The title stored on the resource."',
      "  end", "  actions do", "    read :observe", "    update :rename do", "      accept [:title]",
      "      argument :retry_count, :integer",
      "      emit EditorSmoke.MappingEvents, :renamed do",
      "        fields [{:title, :title}]",
      '        values [old_title: previous(:titl), attempts: "invalid-count", confirmed?: false, "display-title": "Updated"]', "      end",
      "    end",
      "    action :preview, EditorSmoke.MappingResult do",
      "      emit EditorSmoke.MappingEvents, :renamed, fields: [old_title: :headline]",
      "    end", "  end",
      "  pub_sub do", "    module EditorSmoke.Broadcaster",
      '    publish :rename, ["renamed", [:unknown_topic_field, nil]]',
      '    publish_all :update, "updates", except: [:renmae]',
      "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "signal_listener_resource.spark"), [
      "spark 1", "resource EditorSmoke.MappingListener do",
      "  domain EditorSmoke", "  storage ets",
      "  use_options fragments: [EditorSmoke.MappingHandlers]",
      "  attributes do", "    uuid_primary_key :id", "    attribute :title, :string", "  end",
      "  actions do", "    create :record", "    update :store do accept [:title] end",
      '    read :observe do argument :search, :string, description: "The listener lookup term." end',
      "    action :collect do", "      argument :event, :term",
      "      argument :events, {:array, EditorSmoke.MappingEvents.Renamed}", "    end", "  end",
      "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "signal_listener.spark"), [
      "spark 1", "fragment EditorSmoke.MappingHandlers for resource do",
      "  signals_in do", "    from EditorSmoke.MappingEvents do",
      "      on :renamed, :receive, action: :store, read_action: :record,",
      '        inputs: [title: :title], args: [search: :old_title], get_by: [id: :signal_id, title: :"display-title"]',
      "      on :renamed, :collect, batch?: true, argument: :missing",
      "    end", "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "dotted_scope.spark"), [
      "spark 1", "resource EditorSmoke.DottedScopePost do", "  domain EditorSmoke", "  storage ets",
      "  attributes do", "    uuid_primary_key :id", "    attribute :title, :string", "  end",
      "  relationships do belongs_to :author, EditorSmoke.DottedScopeAuthor end",
      "  actions do",
      "    read :matching do",
      "      filter expr(exists(author, profile.contains(parent(ref(:title)), ref(:name))))",
      "    end",
      "    read :conditional do",
      '      filter expr(author.if(ref(:active?), ref(:nickname), "") == "Ada")',
      "    end", "  end",
      "  calculations do",
      '    calculate :words, {:array, :string}, expr(string_split(title, " ", trim?: author.contains(nickname, "Ada")))',
      "  end", "end",
      "resource EditorSmoke.DottedScopeAuthor do", "  domain EditorSmoke", "  storage ets",
      "  attributes do", "    uuid_primary_key :id", "    attribute :nickname, :string",
      "    attribute :title, :integer", "    attribute :active?, :boolean", "  end",
      "  relationships do belongs_to :profile, EditorSmoke.DottedScopeProfile end",
      "  actions do defaults [:read] end", "end",
      "resource EditorSmoke.DottedScopeProfile do", "  domain EditorSmoke", "  storage ets",
      "  attributes do", "    uuid_primary_key :id", "    attribute :name, :string", "  end",
      "  actions do defaults [:read] end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "aggregate_types.spark"), [
      "spark 1", "resource EditorSmoke.AggregateTypes do", "  domain EditorSmoke", "  storage ets",
      "  attributes do",
      "    uuid_primary_key :id", "    attribute :owner_id, :uuid", "    attribute :visible, :boolean",
      "    attribute :headline, :string", "  end",
      "  relationships do has_many :children, __MODULE__, destination_attribute: :owner_id end",
      "  aggregates do",
      "    count :tally, :children", "    exists :any_children, :children",
      "    first :first_visible, :children, :visible", "    first :first_headline, :children, :headline",
      "  end",
      "  calculations do",
      '    calculate :words, {:array, :string}, expr(string_split("note", " ", trim?: ref(:any_children)))',
      '    calculate :valid_reference, :boolean, expr(contains(ref(:headline), ref(:headline)))',
      '    calculate :invalid_reference, :boolean, expr(contains(ref(:visible), ref(:headline)))',
      "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "foreign_keys.spark"), [
      "spark 1", "resource EditorSmoke.ForeignKeys do", "  domain EditorSmoke", "  storage ets",
      "  attributes do",
      "    uuid_primary_key :id", "    attribute :flag, :boolean",
      "  end",
      "  relationships do",
      "    belongs_to :author, __MODULE__",
      "    belongs_to :owner, __MODULE__, source_attribute: :owner_flag,",
      "      destination_attribute: :flag, attribute_type: :boolean",
      "  end",
      "  actions do",
      "    read :lookup do",
      "      get_by [:owner_flag, :author_id]",
      '      filter expr(string_split("label", " ", trim?: arg(:owner_flag)) != [])',
      "    end",
      "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "temporal.spark"), [
      "spark 1", "resource EditorSmoke.Temporal do", "  domain EditorSmoke", "  storage ets",
      "  temporal do recorded_at :written_at end",
      "  attributes do",
      "    uuid_primary_key :id", "    attribute :title, :string",
      "  end",
      "  calculations do",
      "    calculate :overlapping, :boolean, expr(range_overlaps(valid_at, valid_at))",
      "    calculate :unrecorded, :boolean, expr(is_nil(written_ata))",
      "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "quoted_values.spark"), [
      "spark 1", "resource EditorSmoke.QuotedValues do", "  domain EditorSmoke", "  storage ets",
      "  attributes do", "    uuid_primary_key :id",
      "    attribute :status, :atom, constraints: [one_of: [:draft, :published]]", "  end",
      "  actions do", "    read :published do",
      '      filter expr(status == :"published")', "    end", "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "atomic.spark"), [
      "spark 1", "resource EditorSmoke.Atomic do", "  domain nil", "  storage ets",
      "  attributes do", "    uuid_primary_key :id",
      "    attribute :matrix, {:array, {:array, :integer}}, public?: true",
      "    attribute :label, :string, public?: true", "  end",
      "  actions do", "    update :edit do", "      require_atomic? true",
      "      accept [:matrix]", "    end", "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "domain_admission.spark"), [
      "spark 1", "domain EditorSmoke.DeniedDomain do",
      "  use_options validate_config_inclusion?: false", "end",
      "domain EditorSmoke.OpenDomain do",
      "  use_options validate_config_inclusion?: false",
      "  resources do allow_unregistered? true end", "end",
      "resource EditorSmoke.DomainPost do", "  storage ets",
      "  domain EditorSmoke.MissingDomain external",
      "  attributes do uuid_primary_key :id end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "relationship_admission.spark"), [
      "spark 1", "domain EditorSmoke.RelationReject do",
      "  use_options validate_config_inclusion?: false", "end",
      "domain EditorSmoke.RelationAccept do",
      "  use_options validate_config_inclusion?: false",
      "  resources do allow_unregistered? true end", "end",
      "resource EditorSmoke.RelationOwner do",
      "  domain EditorSmoke.Relations", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  relationships do",
      "    has_many :entries, EditorSmoke.RelationEntry do",
      "      destination_attribute :owner_id",
      "      domain EditorSmoke.RelationReject",
      "    end", "  end", "end",
      "resource EditorSmoke.RelationEntry do", "  domain nil", "  storage ets",
      "  attributes do", "    uuid_primary_key :id", "    attribute :owner_id, :uuid",
      "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "tenant_aggregate.spark"), [
      "spark 1",
      "resource EditorSmoke.TenantArticle do",
      "  domain EditorSmoke.TenantAggregates", "  storage ets",
      "  multitenancy do strategy :context end",
      "  attributes do uuid_primary_key :id end",
      "  actions do defaults [:read] end",
      "  relationships do",
      "    has_many :comments, EditorSmoke.TenantComment, destination_attribute: :article_id",
      "  end",
      "  aggregates do",
      "    count :across_tenants, :comments, multitenancy: :bypass",
      "    count :unresolved, EditorSmoke.MissingAggregateTarget, multitenancy: :bypass",
      "  end", "end",
      "resource EditorSmoke.TenantComment do",
      "  domain EditorSmoke.TenantAggregates", "  storage ets",
      "  attributes do", "    uuid_primary_key :id", "    attribute :article_id, :uuid",
      "  end", "  actions do defaults [:read] end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "aggregate_target.spark"), [
      "spark 1",
      "resource EditorSmoke.AggregateSource do",
      "  domain EditorSmoke.AggregateTargets", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  actions do",
      "    defaults [:read]",
      "    read :find do",
      "      filter expr(count(EditorSmoke.UnknownTarget) > 0)",
      "    end", "  end",
      "  aggregates do",
      "    count :from_target, EditorSmoke.UnknownTarget",
      "  end", "end",
      "resource EditorSmoke.KnownTarget do",
      "  domain EditorSmoke.AggregateTargets", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  actions do defaults [:read] end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "aggregate_read_action.spark"), [
      "spark 1",
      "resource EditorSmoke.AggregateReadSource do",
      "  domain EditorSmoke.AggregateRead", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  actions do defaults [:read] end",
      "  aggregates do",
      "    count :from_target, EditorSmoke.AggregateReadTarget",
      "  end",
      "end",
      "resource EditorSmoke.AggregateReadTarget do",
      "  domain EditorSmoke.AggregateRead", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  actions do",
      "    read :selected",
      "    read :alternate",
      "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "aggregate_read_path.spark"), [
      "spark 1",
      "resource EditorSmoke.AggregatePathSource do",
      "  domain EditorSmoke.AggregatePath", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  actions do",
      "    defaults [:read]",
      "    read :matching do",
      "      filter expr(count(links.entries) > 0)",
      "    end", "  end",
      "  aggregates do",
      "    count :nested, [:links, :entries]",
      "  end",
      "  relationships do",
      "    has_many :links, EditorSmoke.AggregatePathLink, destination_attribute: :owner_id",
      "  end", "end",
      "resource EditorSmoke.AggregatePathLink do",
      "  domain EditorSmoke.AggregatePath", "  storage ets",
      "  attributes do", "    uuid_primary_key :id", "    attribute :owner_id, :uuid", "  end",
      "  actions do",
      "    read :selected",
      "    read :alternate",
      "  end",
      "  relationships do",
      "    has_many :entries, EditorSmoke.AggregatePathEntry, destination_attribute: :link_id",
      "  end", "end",
      "resource EditorSmoke.AggregatePathEntry do",
      "  domain EditorSmoke.AggregatePath", "  storage ets",
      "  attributes do", "    uuid_primary_key :id", "    attribute :link_id, :uuid", "  end",
      "  actions do defaults [:read] end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "aggregate_join_action.spark"), [
      "spark 1",
      "resource EditorSmoke.AggregateJoinPost do",
      "  domain EditorSmoke.AggregateJoin", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  actions do",
      "    defaults [:read]",
      "    read :matching do",
      "      filter expr(count(tags) > 0)",
      "    end", "  end",
      "  aggregates do",
      "    count :tag_count, :tags, read_action: :read",
      "  end",
      "  relationships do",
      "    has_many :tag_links, EditorSmoke.AggregateJoinLink, destination_attribute: :post_id",
      "    many_to_many :tags, EditorSmoke.AggregateJoinTag do",
      "      through EditorSmoke.AggregateJoinLink",
      "      join_relationship :tag_links",
      "      source_attribute_on_join_resource :post_id",
      "      destination_attribute_on_join_resource :tag_id",
      "    end", "  end", "end",
      "resource EditorSmoke.AggregateJoinLink do",
      "  domain EditorSmoke.AggregateJoin", "  storage ets",
      "  attributes do",
      "    uuid_primary_key :id", "    attribute :post_id, :uuid", "    attribute :tag_id, :uuid",
      "  end",
      "  actions do",
      "    read :selected do",
      "      argument :minimum, :integer, allow_nil?: false",
      "    end", "  end", "end",
      "resource EditorSmoke.AggregateJoinTag do",
      "  domain EditorSmoke.AggregateJoin", "  storage ets",
      "  attributes do uuid_primary_key :id end",
      "  actions do",
      "    defaults [:read]",
      "    read :limited do",
      "      argument :minimum_tag, :integer, allow_nil?: false",
      "    end", "  end", "end", ""
    ].join("\n"));
    await fs.writeFile(path.join(workspace, "highlight.spark"), [
      "spark 1", "resource EditorSmoke.Highlight do", "  storage embedded", "  attributes do",
      '    attribute :title, :string, default: "Spark test string"', "  end", "end", ""
    ].join("\n"));

    const location = ["--user-data-dir", profile, "--extensions-dir", extensions];
    const installed = spawnSync(cli, [...location, "--install-extension", path.resolve(vsix), "--force"], {
      encoding: "utf8", timeout: 30000
    });
    assert.equal(installed.status, 0, installed.error?.message || installed.stderr);

    const port = mode ? null : await debuggerPort();
    const renderFlags = port ? [
      "--remote-debugging-port=" + port, "--remote-debugging-address=127.0.0.1"
    ] : [];
    child = spawn(editor, [
      ...location, "--skip-welcome", "--skip-release-notes", "--disable-updates", "--disable-workspace-trust",
      ...renderFlags,
      "--extensionDevelopmentPath=" + host, "--extensionTestsPath=" + path.join(host, "run.cjs"),
      workspaceFile
    ], {stdio: ["ignore", "pipe", "pipe"]});
    exit = new Promise(resolve => {
      child.on("error", error => { output += error.message; resolve(1); });
      child.on("exit", code => resolve(code));
    });
    const collect = chunk => { output = (output + chunk).slice(-16000); };
    child.stdout.on("data", collect);
    child.stderr.on("data", collect);

    const data = await until(async () => {
      try {
        return JSON.parse(await fs.readFile(result, "utf8"));
      } catch (error) {
        if (error.code !== "ENOENT" && !(error instanceof SyntaxError)) throw error;
        if (child.exitCode !== null) throw new Error("Editor exited before reporting its results");
        return null;
      }
    }, "extension host results", 120000);
    assert(!data.error, data.error);
    const {extensionPath, ...outcome} = data;
    if (mode) {
      const tokens = spawnSync(editor, [path.join(__dirname, "check_highlighting.cjs")], {
        encoding: "utf8", timeout: 30000,
        env: {...process.env, ELECTRON_RUN_AS_NODE: "1", SPARK_GRAMMAR_ROOT: extensionPath}
      });
      assert.equal(tokens.status, 0, tokens.error?.message || tokens.stderr);
      outcome.highlighting = "installed grammar tokenized by the editor";
      console.log(tokens.stdout.trim());
    } else {
      await checkRenderer(port);
      outcome.highlighting = "matching rendered block colors";
    }
    console.log(JSON.stringify(outcome));
    await fs.writeFile(release, "");
    const exitCode = await Promise.race([exit, delay(10000, 1, {ref: false})]);
    assert.equal(exitCode, 0, "Editor test host did not exit successfully");
  } catch (error) {
    console.error(output);
    throw error;
  } finally {
    await fs.writeFile(release, "").catch(() => {});
    if (child && child.exitCode === null) {
      child.kill();
      await Promise.race([exit, delay(3000)]);
    }
    await fs.rm(workspace, {recursive: true, force: true});
    await fs.rm(root, {recursive: true, force: true});
  }
}

run().catch(error => { console.error(error); process.exitCode = 1; });
