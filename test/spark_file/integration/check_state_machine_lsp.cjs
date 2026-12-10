// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

const assert = require("node:assert/strict");
const {spawn} = require("node:child_process");
const {readFileSync} = require("node:fs");
const path = require("node:path");
const {pathToFileURL} = require("node:url");

const extension = path.resolve(process.argv[2]);
const {connect} = require(path.join(extension, "lsp-transport.cjs"));
const fixture = path.join(__dirname, "state_machine.spark");
const source = readFileSync(fixture, "utf8");
const uri = pathToFileURL(fixture).href;
const server = spawn(process.execPath, [path.join(extension, "lsp-server.cjs")], {
  stdio: ["pipe", "pipe", "inherit"]
});
const queue = [];
let wake;
let request = 0;
let lastBufferVersion = 1;
const send = connect(server.stdout, server.stdin, message => {
  queue.push(message);
  wake?.();
});

async function receive(predicate) {
  let index;
  while ((index = queue.findIndex(predicate)) === -1) {
    await new Promise(resolve => { wake = resolve; });
    wake = undefined;
  }
  timer.refresh();
  return queue.splice(index, 1)[0];
}

async function ask(method, params) {
  const id = ++request;
  send({id, method, params});
  const reply = await receive(message => message.id === id);
  assert(!reply.error, JSON.stringify(reply.error));
  return reply.result;
}

async function diagnostics() {
  const message = await receive(message =>
    message.method === "textDocument/publishDiagnostics" && message.params.uri === uri &&
      message.params.version === lastBufferVersion);
  return message.params.diagnostics;
}

async function labels(text, segment) {
  return (await completions(text, segment)).map(item => item.label);
}

async function completions(text, segment) {
  const lines = text.split("\n");
  const line = lines.findIndex(line => line.includes(segment));
  assert(line >= 0, "Missing completion marker " + segment);
  const character = lines[line].indexOf(segment) + segment.length;
  return ask("textDocument/completion", {
    textDocument: {uri}, position: {line, character}
  });
}

async function hover(text, segment) {
  const lines = text.split("\n");
  const line = lines.findIndex(line => line.includes(segment));
  assert(line >= 0, "Missing hover marker " + segment);
  const character = lines[line].indexOf(segment) + segment.length - 1;
  return ask("textDocument/hover", {textDocument: {uri}, position: {line, character}});
}

function change(text, version) {
  lastBufferVersion = version;
  send({method: "textDocument/didChange", params: {
    textDocument: {uri, version}, contentChanges: [{text}]
  }});
}

function highlight(text, diagnostic) {
  const {start, end} = diagnostic.range;
  assert.equal(start.line, end.line);
  return text.split("\n")[start.line].slice(start.character, end.character);
}

async function check() {
  await ask("initialize", {
    capabilities: {}, initializationOptions: {mixPath: path.resolve(process.argv[3])}
  });
  send({method: "textDocument/didOpen", params: {
    textDocument: {uri, version: 1, languageId: "ash-spark", text: source}
  }});
  const feedback = await diagnostics();
  assert.deepEqual(feedback.filter(item => item.severity === 1), []);
  const warning = feedback.find(item => item.severity === 2 && item.message.includes("has arguments"));
  assert(warning, JSON.stringify(feedback));
  assert.equal(highlight(source, warning), "read");

  const helpers = await labels(source, "      change ");
  assert(helpers.includes("transition_state"));
  assert(helpers.includes("next_state"));
  const targets = await labels(source, "transition_state(");
  assert.deepEqual(targets.filter(label => label.startsWith(":")), [":accepted"]);
  assert((await labels(source, "expr(con")).includes("contains"));
  const transition = await hover(source, "transition :accept");
  assert(transition);
  assert.equal(highlight(source, transition), ":accept");
  assert(transition.contents.some(item =>
    (typeof item === "string" ? item : item.value).includes("corresponding action")));

  const invalid = source.replace("transition_state(:accepted)", "transition_state(:accpted)");
  change(invalid, 2);
  const errors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(errors.length, 1, JSON.stringify(errors));
  assert.match(errors[0].message, /transition_state: unknown state :accpted/);
  assert.equal(highlight(invalid, errors[0]), ":accpted");

  const inactive = source
    .replace(/^  use_options fragments:.*\n/m, "")
    .split("\nfragment ")[0];
  change(inactive, 3);
  const inactiveErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert(inactiveErrors.some(item => item.message.includes("unknown change 'transition_state'")));
  const inactiveHelpers = await labels(inactive, "      change ");
  assert(!inactiveHelpers.includes("transition_state"));
  assert(!inactiveHelpers.includes("next_state"));

  const configured = [
    "spark 1", "resource SparkExamples.RegisteredSearch do", "  storage embedded",
    "  search_index do", "    settings do", "      visibility :shared",
    "    end", "  end", "end", ""
  ].join("\n");
  change(configured, 4);
  assert.deepEqual(await diagnostics(), []);
  for (const [text, expected] of [
    ["search_index", "Configure the search index for this resource."],
    ["settings", "Settings supplied by the installed search extension."],
    ["visibility", "Who can search the index."]
  ]) {
    const item = await hover(configured, text);
    assert(item, "Missing hover for " + text);
    assert.equal(highlight(configured, item), text);
    assert(item.contents.some(content =>
      (typeof content === "string" ? content : content.value).includes(expected)));
  }
  const visibilityValues = await labels(configured, "visibility :");
  assert.deepEqual(visibilityValues.sort(), [":private", ":shared"]);

  const misplaced = configured.replace("visibility :shared", "authorize_if always()");
  change(misplaced, 5);
  const misplacedErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(misplacedErrors.length, 1, JSON.stringify(misplacedErrors));
  assert.match(misplacedErrors[0].message, /Unknown declaration 'authorize_if'/);
  assert.equal(highlight(misplaced, misplacedErrors[0]), "authorize_if");

  const reactor = [
    "spark 1", "reactor SparkExamples.MiddlewareWorkflow do", "  middlewares do",
    "    middleware Reactor.Middleware.Telemetry do", '      description "Report workflow events."',
    "    end", "  end", "  collect :result do", "    argument :value, value(:ready)",
    "  end", "end", ""
  ].join("\n");
  change(reactor, 6);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(reactor, "    ")).includes("middleware"));
  const middlewareSection = await hover(reactor, "middlewares");
  assert(middlewareSection);
  assert.equal(highlight(reactor, middlewareSection), "middlewares");
  assert(middlewareSection.contents.some(content =>
    (typeof content === "string" ? content : content.value).includes("Middleware to be added")));
  const invalidMiddleware = reactor.replace("description ", "descripton ");
  change(invalidMiddleware, 7);
  const middlewareErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(middlewareErrors.length, 1, JSON.stringify(middlewareErrors));
  assert.match(middlewareErrors[0].message, /descripton/);
  assert.equal(highlight(invalidMiddleware, middlewareErrors[0]), "descripton");

  const colliding = [
    "spark 1", "resource SparkExamples.SearchAudit do", "  storage embedded",
    "  search_index do settings do visibility :shared end end",
    "  index_audit do end",
    "  attributes do attribute :status, :string end",
    "  actions do",
    "    create :index do",
    '      change write_audit_status(:status, "recorded")',
    "    end", "  end", "end", ""
  ].join("\n");
  change(colliding, 8);
  const collisions = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(collisions.length, 1, JSON.stringify(collisions));
  assert.match(collisions[0].message, /write_index_status.*conflicts with an existing registration/);
  assert.equal(highlight(colliding, collisions[0]), "resource");
  assert((await labels(colliding, "      change ")).includes("write_audit_status"));
  assert((await labels(colliding, "write_audit_status(")).includes(":status"));

  const auditOnly = colliding.replace("  search_index do settings do visibility :shared end end\n", "");
  change(auditOnly, 9);
  assert.deepEqual(await diagnostics(), []);

  const aggregate = [
    "spark 1", "resource SparkExamples.Integration.DefaultsParent do", "  storage ets",
    "  domain SparkExamples.Integration",
    "  attributes do uuid_primary_key :id end",
    "  relationships do",
    "    has_many :children, SparkExamples.Integration.DefaultsChild, destination_attribute: :parent_id",
    "  end",
    "  actions do defaults [:read] end",
    "  code_interface do", "    define :index do", "      action :read",
    "      default_options [query: [aggregate: {:matches, :count, :children, [",
    '        query: [filter: expr(contains(label, "match"))]',
    "      ]}]]", "    end", "  end", "end",
    "resource SparkExamples.Integration.DefaultsChild do", "  storage ets",
    "  domain SparkExamples.Integration",
    "  attributes do", "    uuid_primary_key :id", "    attribute :label, :string", "  end",
    "  relationships do belongs_to :parent, SparkExamples.Integration.DefaultsParent end",
    "  actions do defaults [:read] end", "end", ""
  ].join("\n");
  change(aggregate, 10);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(aggregate, "expr(contains(")).includes("label"));
  const invalidAggregate = aggregate.replace("contains(label", "contains(lable");
  change(invalidAggregate, 11);
  const aggregateErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(aggregateErrors.length, 1, JSON.stringify(aggregateErrors));
  assert.match(aggregateErrors[0].message, /No such field lable/);
  assert.equal(highlight(invalidAggregate, aggregateErrors[0]), "lable");

  const sort = [
    "spark 1", "resource SparkExamples.Integration.DefaultSort do", "  storage ets",
    "  domain SparkExamples.Integration", "  attributes do", "    uuid_primary_key :id",
    "    attribute :points, :integer", "  end", "  actions do defaults [:read] end",
    "  code_interface do", "    define :ranked do", "      action :read",
    "      default_options [query: [",
    "        filter: where(points > 0, points < 10),",
    "        sort: [{calc(points * 2, type: :integer), :desc}]",
    "      ]]", "    end", "  end", "end", ""
  ].join("\n");
  change(sort, 12);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(sort, "sort: [{calc(")).includes("points"));
  const invalidSort = sort.replace("calc(points", "calc(pionts");
  change(invalidSort, 13);
  const sortErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(sortErrors.length, 1, JSON.stringify(sortErrors));
  assert.match(sortErrors[0].message, /No such field pionts/);
  assert.equal(highlight(invalidSort, sortErrors[0]), "pionts");

  const calculations = [
    "spark 1", "resource SparkExamples.Integration.IndexWithCaption do", "  storage ets",
    "  domain SparkExamples.Integration",
    "  search_index do settings do visibility :shared end end",
    "  attributes do", "    uuid_primary_key :id", "    attribute :title, :string", "  end",
    "  actions do defaults [:read] end",
    "  code_interface do", "    define :index do", "      action :read",
    "      default_options [query: [",
    '        calculate: {:heading, :string, expr(title <> "?")},',
    '        calculate: {:caption, :string, index_caption(expr(title <> "."))}',
    "      ]]", "    end", "  end", "end", ""
  ].join("\n");
  change(calculations, 14);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(calculations, "calculate: {:caption, :string, ")).includes("index_caption"));
  assert((await labels(calculations, "index_caption(expr(")).includes("title"));

  const invalidCalculations = calculations.replaceAll("expr(title", "expr(titel");
  change(invalidCalculations, 15);
  const calculationErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(calculationErrors.length, 2, JSON.stringify(calculationErrors));
  assert(calculationErrors.every(item => /No such field titel/.test(item.message)));
  assert.deepEqual(calculationErrors.map(item => highlight(invalidCalculations, item)), ["titel", "titel"]);
  assert.equal(new Set(calculationErrors.map(item => item.range.start.line)).size, 2);

  const paginated = aggregate
    .replace("default_options [query: [aggregate:", "default_options [query: [limit: 3, aggregate:")
    .replace("query: [filter: expr(", "query: [limit: 1, offset: 2, filter: expr(");
  change(paginated, 16);
  const paginationErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.deepEqual(paginationErrors.map(item => highlight(paginated, item)), ["limit", "offset"]);
  assert(paginationErrors.every(item => /Cannot set .* on aggregate query/.test(item.message)));
  const repaired = paginated.replace("query: [limit: 1, offset: 2,", "query: [limit: nil, offset: 0,");
  change(repaired, 17);
  assert.deepEqual(await diagnostics(), []);

  if (process.env.SPARK_CHECK_APP_LIB) {
    const graphql = readFileSync(path.join(__dirname, "../fixtures/graphql_posts.spark"), "utf8");
    change(graphql, 18);
    assert.deepEqual(await diagnostics(), []);
    assert((await labels(graphql, "            get SparkExamples.GraphQL.")).includes("SparkExamples.GraphQL.Post"));
    assert((await labels(graphql, "                list :posts, :read, ")).includes("description"));
    const graphqlQueries = await hover(graphql, "        queries");
    assert(graphqlQueries, "Missing hover information for the registered GraphQL query section");
    assert.equal(highlight(graphql, graphqlQueries), "queries");

    const invalidGraphql = graphql.replace("            get SparkExamples", "            policy always()\n            get SparkExamples");
    change(invalidGraphql, 19);
    const graphqlErrors = (await diagnostics()).filter(item => item.severity === 1);
    assert.equal(graphqlErrors.length, 1, JSON.stringify(graphqlErrors));
    assert.match(graphqlErrors[0].message, /Unknown declaration 'policy'/);
    assert.equal(highlight(invalidGraphql, graphqlErrors[0]), "policy");
    console.log("Registered AshGraphql completion, hover, and diagnostics passed.");
  }

  if (process.env.SPARK_CHECK_APP_LIB) {
    const postgres = [
      "spark 1", "resource SparkExamples.Integration.PostgresPost do",
      "  domain SparkExamples.Integration",
      "  postgres do", '    table "posts"', "    repo SparkExamples.Integration.PostgresRepo", "  end",
      "  attributes do", "    uuid_primary_key :id", "    attribute :title, :string", "  end",
      "  actions do", "    defaults [:read]", "    read :search do",
      '      filter expr(ilike(title, "hello%"))', "    end", "  end", "end", ""
    ].join("\n");
    change(postgres, 20);
    assert.deepEqual(await diagnostics(), []);
    const functions = await labels(postgres, "      filter expr(");
    assert(functions.includes("ilike"), JSON.stringify(functions));
    const postgresSection = await hover(postgres, "postgres");
    assert(postgresSection, "Missing hover for the registered PostgreSQL section");
    assert.equal(highlight(postgres, postgresSection), "postgres");

    const withoutPostgres = postgres.replace(/  postgres do\n[\s\S]*?^  end/m, "  storage ets");
    change(withoutPostgres, 21);
    const noPostgres = (await diagnostics()).filter(item => item.severity === 1);
    assert.equal(noPostgres.length, 1, JSON.stringify(noPostgres));
    assert.match(noPostgres[0].message, /No such function ilike/);
    assert.equal(highlight(withoutPostgres, noPostgres[0]), "ilike");
    assert(!(await labels(withoutPostgres, "      filter expr(")).includes("ilike"));
    console.log("Registered AshPostgres changes expression completion and diagnostics by resource.");
  }

  const wildcard = source
    .replace("default_initial_state :pending", "default_initial_state :pending\n    deprecated_states [:retired]")
    .replace("transition :accept, from: :pending, to: :accepted", "transition :*, from: :pending, to: :*")
    .replace("transition_state(:accepted)", "transition_state(target: :accepted)");
  change(wildcard, 22);
  assert.deepEqual((await diagnostics()).filter(item => item.severity === 1), []);
  const wildcardTargets = await labels(wildcard, "transition_state(target: :");
  assert.deepEqual(wildcardTargets.filter(label => label.startsWith(":")), [":accepted", ":archived", ":pending"]);

  const unreachable = source.replace("transition_state(:accepted)", "transition_state(target: :archived)");
  change(unreachable, 23);
  const unreachableErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(unreachableErrors.length, 1, JSON.stringify(unreachableErrors));
  assert.match(unreachableErrors[0].message, /state :archived is not a target of action :accept/);
  assert.equal(highlight(unreachable, unreachableErrors[0]), ":archived");

  if (process.env.SPARK_CHECK_ALGOLIA) {
    const algolia = readFileSync(path.join(__dirname, "algolia.spark"), "utf8");
    change(algolia, 24);
    assert.deepEqual(await diagnostics(), []);
    assert((await labels(algolia, "        hits")).includes("hits_per_page"));
    assert((await labels(algolia, "field :name, implementation(upper")).includes("uppercase_venue_name"));
    const setting = await hover(algolia, "hits_per_page");
    assert.equal(highlight(algolia, setting), "hits_per_page");
    assert(setting.contents.some(item =>
      (typeof item === "string" ? item : item.value).includes("Sets the Algolia")));

    const typo = algolia.replace("hits_per_page 12", "hits_per_pgae 12");
    change(typo, 25);
    const errors = (await diagnostics()).filter(item => item.severity === 1);
    assert.equal(errors.length, 1, JSON.stringify(errors));
    assert.match(errors[0].message, /Unknown declaration 'hits_per_pgae'/);
    assert.equal(highlight(typo, errors[0]), "hits_per_pgae");

    const missingCallback = algolia.replace("uppercase_venue_name", "unknown_venue_name");
    change(missingCallback, 26);
    const callbackErrors = (await diagnostics()).filter(item => item.severity === 1);
    assert.equal(callbackErrors.length, 1, JSON.stringify(callbackErrors));
    assert.match(callbackErrors[0].message, /no implementation bound for 'unknown_venue_name'/);
    assert.equal(highlight(missingCallback, callbackErrors[0]), "unknown_venue_name");
    console.log("Registered Ash.Algolia settings, hover, source ranges, and callback completion passed.");
  }

  const customInput = [
    "spark 1", "resource SparkExamples.Integration.InterfaceInput do", "  storage embedded",
    "  attributes do", "    attribute :title, :string", "    attribute :locale, :string", "  end",
    "  actions do defaults [create: [:title, :locale]] end",
    "  code_interface do", "    define :publish do", "      action :create",
    "      custom_input :body, :string do", "        transform to: :title", "      end",
    "      args [:body, :locale]", "    end", "  end", "end", ""
  ].join("\n");
  change(customInput, 27);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(customInput, "args [:body, :"), [":locale"]);

  const shared = readFileSync(path.join(__dirname, "../fixtures/shared_interfaces.spark"), "utf8");
  change(shared, 28);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(shared, "define :publish, action: :"), [":create", ":read"]);
  assert.deepEqual(await labels(shared, "define_calculation :render, calculation: :"), [":caption"]);
  assert.deepEqual(await labels(shared, "define :publish, action: :create, args: [:"), [":title"]);

  const incompatible = shared.replace("define :browse, action: :read", "define :browse, action: :articles");
  change(incompatible, 29);
  const sharedErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(sharedErrors.length, 1, JSON.stringify(sharedErrors));
  assert.match(sharedErrors[0].message, /SharedInterface.Note refers to a non-existent action articles/);
  assert.equal(highlight(incompatible, sharedErrors[0]), ":articles");

  const policies = readFileSync(path.join(__dirname, "../fixtures/shared_policies.spark"), "utf8");
  change(policies, 30);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(policies, "policy action(:"), [":create", ":read"]);
  const policyFields = await labels(policies, "authorize_if expr(not contains(");
  assert(policyFields.includes("title"));
  assert(!policyFields.includes("article_only") && !policyFields.includes("note_only"));
  const policyHover = await hover(policies, "contains");
  assert.equal(highlight(policies, policyHover), "contains");
  assert(policyHover.contents.some(item =>
    (typeof item === "string" ? item : item.value).includes("first string contains the second")));

  const missingPolicyAction = policies.replace("policy action(:read)", "policy action(:preview)");
  change(missingPolicyAction, 31);
  const policyErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(policyErrors.length, 1, JSON.stringify(policyErrors));
  assert.match(policyErrors[0].message, /no action :preview on SparkExamples.SharedPolicy.Note/);
  assert.equal(highlight(missingPolicyAction, policyErrors[0]), ":preview");

  change(policies, 32);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(policies, "field_policy_bypass :"), [":*", ":secret", ":title"]);

  const invalidFields = policies.replace("field_policy :secret", "field_policy [:id, :typo]");
  change(invalidFields, 33);
  const fieldErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(fieldErrors.length, 4, JSON.stringify(fieldErrors));
  assert(fieldErrors.every(item => item.message.includes("Invalid field reference(s) in field policy")));
  assert.deepEqual(fieldErrors.map(item => highlight(invalidFields, item)).sort(), [":id", ":id", ":typo", ":typo"]);

  const missingCoverage = policies.replace('    field_policy :* do\n      authorize_if always()\n    end\n', "");
  assert.notEqual(missingCoverage, policies);
  change(missingCoverage, 34);
  const coverageErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(coverageErrors.length, 2, JSON.stringify(coverageErrors));
  assert(coverageErrors.every(item => item.message.includes("Missing field reference(s) in field policies: [:title]")));
  assert(coverageErrors.every(item => highlight(missingCoverage, item) === "field_policies"));

  change(policies, 35);
  assert.deepEqual(await diagnostics(), []);

  const compiledFragment = "SparkExamples.Integration.CompiledFieldPolicies";
  const compiledCoverage = [
    "spark 1", "resource SparkExamples.Integration.CompiledCoverage do",
    "  domain SparkExamples.Integration", "  storage ets",
    "  attributes do", "    uuid_primary_key :id", "    attribute :secret, :string, public?: true",
    "  end", "  actions do defaults [read] end",
    "  use_options fragments: [" + compiledFragment + "]", "end", ""
  ].join("\n");
  change(compiledCoverage, 36);
  assert.deepEqual(await diagnostics(), []);
  const missingCompiled = compiledCoverage.replace(
    "    attribute :secret", "    attribute :title, :string, public?: true\n    attribute :secret");
  change(missingCompiled, 37);
  const compiledErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(compiledErrors.length, 1, JSON.stringify(compiledErrors));
  assert.match(compiledErrors[0].message, /Missing field reference\(s\) in field policies: \[:title\]/);
  assert.equal(highlight(missingCompiled, compiledErrors[0]), compiledFragment);
  change(compiledCoverage, 38);
  assert.deepEqual(await diagnostics(), []);

  const tagged = [
    "spark 1", "resource SparkExamples.Integration.TaggedHook do", "  storage embedded",
    "  search_index do",
    '    hook {:caption, index_caption("Published")}',
    "  end", "end", ""
  ].join("\n");
  change(tagged, 39);
  assert.deepEqual(await diagnostics(), []);
  const captionHelpers = await labels(tagged, "hook {:caption, ");
  assert(captionHelpers.includes("index_caption"));
  assert(!captionHelpers.includes("write_index_status"));
  const writeHook = tagged.replace('caption, index_caption("Published")',
    'write, write_index_status(:status, "Published")');
  change(writeHook, 40);
  assert.deepEqual(await diagnostics(), []);
  const writeHelpers = await labels(writeHook, "hook {:write, ");
  assert(writeHelpers.includes("write_index_status"));
  assert(!writeHelpers.includes("index_caption"));
  const badTagPayload = tagged.replace("index_caption", "write_index_status");
  change(badTagPayload, 41);
  const payloadErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(payloadErrors.length, 1, JSON.stringify(payloadErrors));
  assert.match(payloadErrors[0].message, /unknown calculation 'write_index_status'/);
  assert.equal(highlight(badTagPayload, payloadErrors[0]), "write_index_status");

  const directHook = tagged.replace('{:caption, index_caption("Published")}', 'index_caption("Published")');
  change(directHook, 42);
  assert.deepEqual(await diagnostics(), []);
  const directHelpers = await labels(directHook, "    hook ");
  assert(directHelpers.includes("index_caption"));
  assert(!directHelpers.includes("write_index_status"));

  const strictHook = tagged.replace("    hook ", "    strict_hook ");
  change(strictHook, 43);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual((await labels(strictHook, "strict_hook {:")).sort(), [":caption", ":write"]);

  const badTag = strictHook.replace("{:caption,", "{:catpion,");
  change(badTag, 44);
  const tagErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(tagErrors.length, 1, JSON.stringify(tagErrors));
  assert.match(tagErrors[0].message, /unknown tuple tag :catpion, expected :write or :caption/);
  assert.equal(highlight(badTag, tagErrors[0]), ":catpion");

  change(strictHook, 45);
  assert.deepEqual(await diagnostics(), []);

  const atomicInsert = [
    "spark 1", "resource SparkExamples.Integration.AtomicInsert do",
    "  domain SparkExamples.Integration", "  storage ets",
    "  attributes do", "    uuid_primary_key :id", "    attribute :points, :integer", "  end",
    "  relationships do", "    belongs_to :parent, SparkExamples.Integration.AtomicInsert", "  end",
    "  actions do", "    defaults [read]",
    "    create :insert do", "      accept [:points]",
    "      change atomic_set(:points, expr((atomic_ref(:points) || 0) + 1))",
    "    end", "  end", "end", ""
  ].join("\n");
  change(atomicInsert, 46);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(atomicInsert, "atomic_ref(:")).includes(":points"));
  const invalidAtomic = atomicInsert.replace("(atomic_ref(:points) || 0)", "parent.points");
  change(invalidAtomic, 47);
  const atomicErrors = await diagnostics();
  assert.equal(atomicErrors.length, 1, JSON.stringify(atomicErrors));
  assert.equal(atomicErrors[0].message, "atomic_set cannot reference related fields");
  assert.equal(highlight(invalidAtomic, atomicErrors[0]), "parent");
  change(atomicInsert, 48);
  assert.deepEqual(await diagnostics(), []);

  const createFields = await labels(atomicInsert, "atomic_set(:points, expr(");
  assert(createFields.includes("points"));
  assert(createFields.includes("parent_id"));
  assert(!createFields.includes("parent"));

  const updateAtomic = atomicInsert.replace("create :insert do", "update :insert do");
  change(updateAtomic, 49);
  assert.deepEqual(await diagnostics(), []);
  const updateFields = await labels(updateAtomic, "atomic_set(:points, expr(");
  assert(updateFields.includes("parent"));

  const uncheckedAtomic = atomicInsert.replace("+ 1))", "+ 1), cast_atomic?: false)");
  assert.notEqual(uncheckedAtomic, atomicInsert);
  change(uncheckedAtomic, 50);
  assert.deepEqual(await diagnostics(), []);
  const uncheckedFields = await labels(uncheckedAtomic, "atomic_set(:points, expr(");
  assert(uncheckedFields.includes("parent"));

  const atomicStep = atomicInsert.split("\n").find(line => line.includes("change atomic_set("));
  assert(atomicStep, "Missing atomic_set change");
  const createPipeline = atomicInsert
    .replace(atomicStep, "      pipe_through :assign")
    .replace("  actions do", [
      "  pipelines do", "    pipeline :assign do", atomicStep, "    end", "  end", "  actions do"
    ].join("\n"));
  change(createPipeline, 51);
  assert.deepEqual(await diagnostics(), []);
  const pipelineFields = await labels(createPipeline, "atomic_set(:points, expr(");
  assert(pipelineFields.includes("points"));
  assert(pipelineFields.includes("parent_id"));
  assert(!pipelineFields.includes("parent"));

  const sharedPipeline = createPipeline.replace("    create :insert do", [
    "    update :edit do", "      pipe_through :assign", "    end", "    create :insert do"
  ].join("\n"));
  change(sharedPipeline, 52);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(sharedPipeline, "atomic_set(:points, expr(")).includes("parent"));

  const uncheckedPipeline = createPipeline.replace("+ 1))", "+ 1), cast_atomic?: false)");
  assert.notEqual(uncheckedPipeline, createPipeline);
  change(uncheckedPipeline, 53);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(uncheckedPipeline, "atomic_set(:points, expr(")).includes("parent"));

  const globalAtomic = atomicInsert
    .replace(atomicStep, "      argument :delta, :integer")
    .replace("  actions do", [
      "  changes do",
      "    change atomic_set(:points, expr(arg(:delta) + 1)), on: [:create]",
      "  end", "  actions do"
    ].join("\n"));
  change(globalAtomic, 54);
  assert.deepEqual(await diagnostics(), []);
  const globalFields = await labels(globalAtomic, "atomic_set(:points, expr(");
  assert(globalFields.includes("points"));
  assert(!globalFields.includes("parent"));
  assert.deepEqual(await labels(globalAtomic, "expr(arg(:"), ["delta"]);

  const badGlobalArgument = globalAtomic.replace("arg(:delta)", "arg(:delat)");
  change(badGlobalArgument, 55);
  const argumentErrors = await diagnostics();
  assert.equal(argumentErrors.length, 1, JSON.stringify(argumentErrors));
  assert.equal(argumentErrors[0].severity, 2);
  assert.match(argumentErrors[0].message, /Undefined argument `delat` in action :insert/);
  assert.equal(highlight(badGlobalArgument, argumentErrors[0]), ":delat");

  const guardedAtomic = invalidAtomic
    .replace("    create :insert do", "    update :edit\n    create :insert do")
    .replace("expr(parent.points + 1))", "expr(parent.points + 1)), where: [action_is(:edit)]");
  assert(guardedAtomic.includes("where: [action_is(:edit)]"));
  change(guardedAtomic, 56);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(guardedAtomic, "atomic_set(:points, expr(")).includes("parent"));

  const reachableAtomic = guardedAtomic.replace("action_is(:edit)", "action_is(:insert)");
  change(reachableAtomic, 57);
  const reachableErrors = await diagnostics();
  assert.equal(reachableErrors.length, 1, JSON.stringify(reachableErrors));
  assert.equal(reachableErrors[0].message, "atomic_set cannot reference related fields");
  assert.equal(highlight(reachableAtomic, reachableErrors[0]), "parent");
  assert(!(await labels(reachableAtomic, "atomic_set(:points, expr(")).includes("parent"));

  const guardedState = source
    .replace("transition_state(:accepted)", "transition_state(:archived)")
    .replace("transition_state(:archived), where:", "transition_state(target: :archived), where:");
  change(guardedState, 58);
  const guardedStateErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(guardedStateErrors.length, 1, JSON.stringify(guardedStateErrors));
  assert.match(guardedStateErrors[0].message, /state :archived is not a target of action :accept/);
  const guardedValues = await labels(guardedState, "transition_state(target: :");
  assert(guardedValues.includes(":archived"), JSON.stringify(guardedValues));

  const stateChange = "change transition_state(target: :archived), where: [action_is(:accept)]";
  const globalState = source.replace("  actions do", [
    "  changes do", "    " + stateChange + ", on: [:update]", "  end", "  actions do"
  ].join("\n"));
  change(globalState, 59);
  const globalStateErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(globalStateErrors.length, 1, JSON.stringify(globalStateErrors));
  assert.match(globalStateErrors[0].message, /state :archived is not a target of action :accept/);
  assert.equal(highlight(globalState, globalStateErrors[0]), ":archived");
  assert.deepEqual(await labels(globalState, "transition_state(target: :"), [":accepted"]);

  const pipelineState = source
    .replace("  actions do", [
      "  pipelines do", "    pipeline :close do", "      change transition_state(target: :accepted)",
      "    end", "  end", "  actions do"
    ].join("\n"))
    .replace("change transition_state(:accepted)", "pipe_through :close")
    .replace("change next_state()", "pipe_through :close, where: [action_is(:accept)]");
  change(pipelineState, 60);
  assert.deepEqual((await diagnostics()).filter(item => item.severity === 1), []);
  assert.deepEqual(await labels(pipelineState, "transition_state(target: :"), [":accepted"]);

  const incompatibleCallers = pipelineState.replace("pipe_through :close, where: [action_is(:accept)]",
    "pipe_through :close");
  change(incompatibleCallers, 61);
  const pipelineStateErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(pipelineStateErrors.length, 1, JSON.stringify(pipelineStateErrors));
  assert.match(pipelineStateErrors[0].message, /state :accepted is not a target of action :archive/);
  assert.equal(highlight(incompatibleCallers, pipelineStateErrors[0]), ":accepted");
  assert.deepEqual((await labels(incompatibleCallers, "transition_state(target: :"))
    .filter(label => label.startsWith(":")), []);

  const unknownGuardedState = source.replace("transition_state(:archived), where:",
    "transition_state(:archvied), where:");
  change(unknownGuardedState, 62);
  const unknownGuardedErrors = (await diagnostics()).filter(item => item.severity === 1);
  assert.equal(unknownGuardedErrors.length, 1, JSON.stringify(unknownGuardedErrors));
  assert.match(unknownGuardedErrors[0].message, /unknown state :archvied/);
  assert.equal(highlight(unknownGuardedState, unknownGuardedErrors[0]), ":archvied");

  const quotedChoices = [
    "spark 1", "resource SparkExamples.Integration.QuotedChoices do", "  storage embedded",
    "  search_index do end", "  attributes do",
    "    attribute :status, :atom, constraints: [one_of: [:draft, :published]]", "  end",
    "  calculations do",
    '    calculate :label, :string, bounded_caption(value: "Draft post")',
    '    calculate :ready, :boolean, expr(status == :"published")',
    "  end", "end", ""
  ].join("\n");
  change(quotedChoices, 63);
  assert.deepEqual((await diagnostics()).filter(item => item.severity === 1), []);
  const captions = await completions(quotedChoices, 'bounded_caption(value: "Draft ');
  assert.deepEqual(captions.map(item => item.label).sort(), ['"Draft post"', '"Published post"']);
  for (const item of captions) {
    assert.equal(highlight(quotedChoices, item.textEdit), '"Draft post"');
    assert.equal(item.textEdit.newText, item.label);
  }

  const statuses = await completions(quotedChoices, 'status == :"publ');
  assert.deepEqual(statuses.map(item => item.label).sort(), [":draft", ":published"]);
  const published = statuses.find(item => item.label === ":published");
  assert.equal(published.filterText, ':"published"');
  assert.equal(highlight(quotedChoices, published.textEdit), ':"published"');
  assert.equal(published.textEdit.newText, ":published");

  const unfinishedCaption = quotedChoices.replace('"Draft post")', '"Draft)');
  change(unfinishedCaption, 64);
  await diagnostics();
  const unfinished = await completions(unfinishedCaption, 'bounded_caption(value: "Draft');
  const draft = unfinished.find(item => item.label === '"Draft post"');
  assert(draft, JSON.stringify(unfinished));
  assert.equal(highlight(unfinishedCaption, draft.textEdit), '"Draft');
  assert.equal(draft.textEdit.newText, '"Draft post"');
  assert.equal(unfinishedCaption.split("\n")[draft.textEdit.range.end.line]
    [draft.textEdit.range.end.character], ")");

  const typedArguments = [
    "spark 1", "resource SparkExamples.Integration.TypedArguments do",
    "  domain SparkExamples.Integration", "  storage ets",
    "  attributes do", "    uuid_primary_key :id", "    attribute :points, :float",
    "    attribute :title, :string", "  end", "  calculations do",
    "    calculate :formatted, :float, expr(round(points, arg(:precision))) do",
    "      argument :precision, :string", "    end",
    "    calculate :nested, :float, expr(round(points, string_downcase(title)))",
    '    calculate :rejoined, :string, expr(string_join(string_split(title, " "), "-"))',
    "  end", "end", ""
  ].join("\n");
  change(typedArguments, 65);
  const typeWarnings = await diagnostics();
  assert.deepEqual(typeWarnings.map(item => [item.severity, highlight(typedArguments, item), item.message]), [
    [2, "arg(:precision)", "Argument 2 to expression function `round` expects :integer."],
    [2, "string_downcase(title)", "Argument 2 to expression function `round` expects :integer."]
  ]);

  const correctedArguments = typedArguments
    .replace("argument :precision, :string", "argument :precision, :integer")
    .replace("string_downcase(title)", "string_length(title)");
  change(correctedArguments, 66);
  assert.deepEqual(await diagnostics(), []);

  const nestedResult = [
    "spark 1", "resource SparkExamples.Integration.NestedResult do",
    "  domain SparkExamples.Integration", "  storage ets",
    "  attributes do", "    uuid_primary_key :id", "    attribute :title, :string", "  end",
    "  calculations do",
    "    calculate :shift, :utc_datetime, expr(ago(string_length(title), :day))",
    "  end", "end", ""
  ].join("\n");
  change(nestedResult, 67);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(nestedResult, "ago(string_length(title), :")).includes(":day"));

  const wrongNestedType = nestedResult.replace("string_length(title)", "string_downcase(title)");
  change(wrongNestedType, 68);
  const nestedWarnings = await diagnostics();
  assert(nestedWarnings.some(item => item.severity === 2 &&
    highlight(wrongNestedType, item) === "string_downcase(title)"));
  assert(!(await labels(wrongNestedType, "ago(string_downcase(title), :")).includes(":day"));

  const lookupOperand = [
    "spark 1", "resource SparkExamples.Integration.LookupOperand do",
    "  domain SparkExamples.Integration", "  storage ets",
    "  attributes do", "    uuid_primary_key :id", "    attribute :version, :integer",
    "    attribute :slug, :string", "  end",
    "  actions do", "    read :find do", "      get_by [:version]",
    "      filter expr(ago(arg(:version), :day) < now())",
    "    end", "  end", "end", ""
  ].join("\n");
  change(lookupOperand, 69);
  assert((await diagnostics()).every(item => item.severity !== 1));
  assert((await labels(lookupOperand, "ago(arg(:version), :")).includes(":day"));

  const wrongLookupType = lookupOperand.replace("get_by [:version]", "get_by [:slug]")
    .replace("arg(:version)", "arg(:slug)");
  change(wrongLookupType, 70);
  assert((await diagnostics()).some(item => item.severity === 2 &&
    highlight(wrongLookupType, item) === "arg(:slug)"));
  assert(!(await labels(wrongLookupType, "ago(arg(:slug), :")).includes(":day"));

  const sharedInputs = [
    "spark 1", "resource SparkExamples.Integration.SharedInputs do",
    "  domain SparkExamples.Integration", "  storage ets",
    "  attributes do", "    uuid_primary_key :id", "    attribute :points, :integer",
    "    attribute :precision, :integer", "  end",
    "  pipelines do", "    pipeline :assign do",
    "      change set_attribute(:points, expr(round(arg(:scale), ref(:precision))))",
    "    end", "  end",
    "  actions do",
    "    create :publish do", "      argument :scale, :integer", "      pipe_through :assign", "    end",
    "    update :edit do", "      argument :scale, :float", "      pipe_through :assign", "    end",
    "  end", "end", ""
  ].join("\n");
  change(sharedInputs, 71);
  assert((await diagnostics()).every(item => item.severity !== 1));
  assert((await labels(sharedInputs, "round(arg(:scale), ref(:")).includes(":precision"));

  const incompatibleCaller = sharedInputs.replace("argument :scale, :float", "argument :scale, :string");
  change(incompatibleCaller, 72);
  const seesScaleType = item => item.severity === 2 &&
    item.message.includes("Argument 1 to expression function `round`");
  const callerWarnings = (await diagnostics()).filter(seesScaleType);
  assert.equal(callerWarnings.length, 1, JSON.stringify(callerWarnings));
  assert.equal(highlight(incompatibleCaller, callerWarnings[0]), "arg(:scale)");
  assert(!(await labels(incompatibleCaller, "round(arg(:scale), ref(:")).includes(":precision"));

  const guardedCaller = incompatibleCaller.replace("argument :scale, :string\n      pipe_through :assign",
    "argument :scale, :string\n      pipe_through :assign, where: [action_is(:publish)]");
  change(guardedCaller, 73);
  assert.deepEqual((await diagnostics()).filter(seesScaleType), []);
  assert((await labels(guardedCaller, "round(arg(:scale), ref(:")).includes(":precision"));

  const globalInput = incompatibleCaller
    .replace(/^  pipelines do\n[\s\S]*?^  end/m, [
      "  changes do", "    change set_attribute(:points, expr(round(arg(:scale), ref(:precision)))), on: [:update]",
      "  end"
    ].join("\n"))
    .replaceAll("      pipe_through :assign\n", "");
  change(globalInput, 74);
  const globalInputWarnings = (await diagnostics()).filter(seesScaleType);
  assert.equal(globalInputWarnings.length, 1, JSON.stringify(globalInputWarnings));
  assert.equal(highlight(globalInput, globalInputWarnings[0]), "arg(:scale)");

  const softDestroy = [
    "spark 1", "resource SparkExamples.Integration.SoftDestroy do",
    "  domain SparkExamples.Integration", "  storage ets",
    "  attributes do", "    uuid_primary_key :id", "    attribute :archived, :boolean", "  end",
    "  validations do",
    "    validate present(:reasno), on: :destroy",
    "    validate present(:update_only), on: :update, where: action_is(:archive)",
    "  end",
    "  actions do", "    defaults [:read]", "    destroy :archive do",
    "      soft? true", "      require_atomic? false", "      argument :reason, :string",
    "      change set_attribute(:archived, true)", "    end", "  end", "end", ""
  ].join("\n");
  change(softDestroy, 75);
  assert.deepEqual((await diagnostics()).map(item => [item.severity, highlight(softDestroy, item)]),
    [[2, ":reasno"]]);
  assert((await labels(softDestroy, "present(:")).includes(":reason"));
  const correctedDestroy = softDestroy.replace(":reasno", ":reason");
  change(correctedDestroy, 76);
  assert.deepEqual(await diagnostics(), []);

  const comparisons = [
    "spark 1", "resource SparkExamples.Integration.Comparisons do",
    "  domain SparkExamples.Integration", "  storage ets",
    "  attributes do", "    uuid_primary_key :id", "    attribute :points, :integer", "  end",
    "  validations do",
    "    validate compare(:minimum, greater_than: {:ref, :floor}), on: :read",
    "  end", "  actions do", "    read :search do",
    "      argument :minimum, :integer", "      argument :floor, :integer",
    "      argument :search_only, :integer",
    "    end", "    read :browse do",
    "      argument :minimum, :integer", "      argument :floor, :integer",
    "    end", "  end", "end", ""
  ].join("\n");
  change(comparisons, 77);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(comparisons, "compare(:"), [":floor", ":minimum"]);
  assert.deepEqual(await labels(comparisons, "greater_than: {:ref, :"), [":floor", ":minimum"]);

  const invalidComparison = comparisons.replace(":ref, :floor", ":ref, :flor");
  change(invalidComparison, 78);
  assert.deepEqual((await diagnostics()).map(item => [item.severity, highlight(invalidComparison, item)]),
    [[2, ":flor"]]);

  const guardedComparison = comparisons.replace("on: :read", "on: :read, where: action_is(:search)");
  change(guardedComparison, 79);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(guardedComparison, "greater_than: {:ref, :"),
    [":floor", ":minimum", ":search_only"]);

  const unavailableOperands = guardedComparison.replace(
    "compare(:minimum, greater_than: {:ref, :floor})",
    "compare(:points, greater_than: {:ref, :points})");
  change(unavailableOperands, 80);
  const unavailableWarnings = await diagnostics();
  assert.equal(unavailableWarnings.length, 2, JSON.stringify(unavailableWarnings));
  const operandTokens = unavailableWarnings.sort((a, b) => a.range.start.character - b.range.start.character);
  assert(operandTokens.every(item => item.severity === 2 &&
    item.message === "Unknown argument :points in action :search." &&
    highlight(unavailableOperands, item) === ":points"));
  assert.notDeepEqual(operandTokens[0].range, operandTokens[1].range);
  change(guardedComparison, 81);
  assert.deepEqual(await diagnostics(), []);

  const argumentChecks = comparisons.replace(
    "compare(:minimum, greater_than: {:ref, :floor})",
    "argument_equals(:search_only, :search_only)");
  change(argumentChecks, 82);
  const argumentWarnings = await diagnostics();
  assert.deepEqual(argumentWarnings.map(item => [
    item.severity, highlight(argumentChecks, item), item.message
  ]), [[2, ":search_only", "Unknown argument :search_only in action :browse."]]);
  assert.equal(argumentWarnings[0].range.start.character,
    argumentChecks.split("\n")[argumentWarnings[0].range.start.line].indexOf(":search_only"));
  assert.deepEqual(await labels(argumentChecks, "argument_equals(:"), [":floor", ":minimum"]);
  assert.deepEqual(await labels(argumentChecks, "argument_equals(:search_only, :"), []);

  const guardedArguments = argumentChecks.replace("on: :read", "on: :read, where: action_is(:search)");
  change(guardedArguments, 83);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(guardedArguments, "argument_equals(:"),
    [":floor", ":minimum", ":search_only"]);

  const guardedPreparation = comparisons
    .replace('  validations do', '  preparations do')
    .replace("validate compare(:minimum, greater_than: {:ref, :floor}), on: :read",
      "prepare build(limit: 1), where: [present(:missing), action_is(:search), present(:search_only)]");
  change(guardedPreparation, 84);
  const guardWarnings = await diagnostics();
  assert.deepEqual(guardWarnings.map(item => [item.severity, highlight(guardedPreparation, item), item.message]),
    [[2, ":missing", "Unknown argument :missing in actions :browse, :search."]]);
  assert.deepEqual(await labels(guardedPreparation, "where: [present(:"), [":floor", ":minimum"]);

  const reorderedPreparation = guardedPreparation.replace(
    "present(:missing), action_is(:search)", "action_is(:search), present(:missing)");
  change(reorderedPreparation, 85);
  const narrowedWarnings = await diagnostics();
  assert.deepEqual(narrowedWarnings.map(item => [item.severity, highlight(reorderedPreparation, item), item.message]),
    [[2, ":missing", "Unknown argument :missing in action :search."]]);
  assert.deepEqual(await labels(reorderedPreparation, "action_is(:search), present(:"),
    [":floor", ":minimum", ":search_only"]);

  const chainedInput = [
    "spark 1", "resource SparkExamples.Integration.ChainedInput do", "  storage embedded",
    "  attributes do attribute :title, :string end",
    "  actions do defaults [create: [:title]] end",
    "  code_interface do", "    define :publish do", "      action :create",
    "      custom_input :body, :string do transform to: :stage end",
    "      custom_input :stage, :string do transform to: :title end",
    "      custom_input :unused, :string",
    "      args [:body]", "    end", "  end", "end", ""
  ].join("\n");
  change(chainedInput, 86);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(chainedInput, "custom_input :body, :string do transform to: :"),
    [":stage", ":title"]);

  const brokenInput = chainedInput.replace("transform to: :stage", "transform to: :stgae");
  change(brokenInput, 87);
  const transformWarnings = await diagnostics();
  assert.deepEqual(transformWarnings.map(item => [item.severity, highlight(brokenInput, item)]),
    [[2, ":stgae"]]);
  assert.match(transformWarnings[0].message, /Cannot transform custom input :body to :stgae/);

  const unfinishedInput = chainedInput.replace("transform to: :stage", "transform to: :");
  change(unfinishedInput, 88);
  await diagnostics();
  assert.deepEqual(await labels(unfinishedInput, "custom_input :body, :string do transform to: :"),
    [":stage", ":title"]);

  const reverseChain = chainedInput.replace(
    "      custom_input :body, :string do transform to: :stage end\n" +
    "      custom_input :stage, :string do transform to: :title end",
    "      custom_input :stage, :string do transform to: :title end\n" +
    "      custom_input :body, :string do transform to: :stage end");
  change(reverseChain, 89);
  const orderWarnings = await diagnostics();
  assert.deepEqual(orderWarnings.map(item => [item.severity, highlight(reverseChain, item)]),
    [[2, ":stage"]]);
  assert.match(orderWarnings[0].message, /Custom inputs are processed in declaration order/);
  assert.deepEqual(await labels(reverseChain, "custom_input :body, :string do transform to: :"),
    [":title"]);

  change(chainedInput, 90);
  assert.deepEqual(await diagnostics(), []);

  const privateTransform = chainedInput
    .replace("  actions do defaults [create: [:title]] end", [
      "  actions do", "    create :create do", "      accept [:title]",
      "      argument :credential, :string, public?: false", "    end", "  end"
    ].join("\n"))
    .replace("transform to: :stage end", "transform to: :credential end");
  change(privateTransform, 91);
  const privateWarnings = await diagnostics();
  assert.deepEqual(privateWarnings.map(item => [item.severity, highlight(privateTransform, item)]),
    [[2, ":credential"]]);
  assert.match(privateWarnings[0].message, /private argument on the target action/);
  assert.deepEqual(await labels(privateTransform, "custom_input :body, :string do transform to: :"),
    [":stage", ":title"]);

  const privateOptions = privateTransform.replace("transform to: :credential end", "transform to: :stage end")
    .replace("      args [:body]", '      args [:body]\n      default_options [private_arguments: %{credential: "configured"}]');
  change(privateOptions, 92);
  assert.deepEqual(await diagnostics(), []);

  const invalidPrivateDefaults = privateOptions
    .replace("argument :credential, :string, public?: false", [
      "argument :credential, :string, public?: false",
      "      argument :enabled, :boolean, public?: false",
      "      argument :locale, :string"
    ].join("\n"))
    .replace('%{credential: "configured"}', '%{credential: "configured", locale: "en", credental: "bad"}');
  change(invalidPrivateDefaults, 93);
  const invalidPrivateKeys = await diagnostics();
  assert.deepEqual(invalidPrivateKeys.map(item => [item.severity, highlight(invalidPrivateDefaults, item)]).sort(),
    [[2, "credental"], [2, "locale"]]);
  assert.deepEqual(await labels(invalidPrivateDefaults, 'credential: "configured", '), ["enabled"]);

  const correctedPrivateDefaults = invalidPrivateDefaults.replace('locale: "en", credental: "bad"', "enabled: true");
  change(correctedPrivateDefaults, 94);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(correctedPrivateDefaults, "enabled: "), ["false", "true"]);

  const invalidPrivateValue = correctedPrivateDefaults.replace("enabled: true", 'enabled: "invalid"');
  change(invalidPrivateValue, 95);
  const invalidPrivateValues = await diagnostics();
  assert.deepEqual(invalidPrivateValues.map(item => [item.severity, highlight(invalidPrivateValue, item)]),
    [[2, '"invalid"']]);
  assert.match(invalidPrivateValues[0].message, /Invalid default for private argument :enabled/);
  change(correctedPrivateDefaults, 96);
  assert.deepEqual(await diagnostics(), []);

  const constPrivateValue = invalidPrivateValue.replace(
    /(^resource .+ do\n)/m,
    '$1  @private %{credential: "configured", enabled: "invalid"}\n'
  ).replace('private_arguments: %{credential: "configured", enabled: "invalid"}',
    'private_arguments: @private');
  change(constPrivateValue, 97);
  const constPrivateWarnings = await diagnostics();
  assert.deepEqual(constPrivateWarnings.map(item => [item.severity, highlight(constPrivateValue, item)]),
    [[2, "@private"]]);
  assert.match(constPrivateWarnings[0].message, /Invalid default for private argument :enabled/);
  change(constPrivateValue.replace('enabled: "invalid"', 'enabled: true'), 98);
  assert.deepEqual(await diagnostics(), []);

  const constPrivateKey = invalidPrivateValue.replace(
    /(^resource .+ do\n)/m,
    "$1  @toggle :enabled\n"
  ).replace('%{credential: "configured", enabled: "invalid"}',
    '%{@toggle => "invalid", credential: "configured"}');
  change(constPrivateKey, 99);
  const constKeyWarnings = await diagnostics();
  assert.deepEqual(constKeyWarnings.map(item => [item.severity, highlight(constPrivateKey, item)]),
    [[2, '"invalid"']]);
  assert.match(constKeyWarnings[0].message, /Invalid default for private argument :enabled/);
  const unknownConstKey = constPrivateKey.replace("@toggle :enabled", "@toggle :enabld");
  change(unknownConstKey, 100);
  const unknownConstKeyWarnings = await diagnostics();
  assert.equal(unknownConstKeyWarnings.length, 1);
  assert.equal(highlight(unknownConstKey, unknownConstKeyWarnings[0]), "@toggle");
  assert.match(unknownConstKeyWarnings[0].message, /Unknown private argument :enabld/);
  change(correctedPrivateDefaults, 101);
  assert.deepEqual(await diagnostics(), []);

  const reusableDefaults = correctedPrivateDefaults.replace(
    /(^resource .+ do\n)/m,
    '$1  @defaults [private_arguments: %{credential: "configured", enabled: true}]\n'
  ).replace('default_options [private_arguments: %{credential: "configured", enabled: true}]',
    'default_options @defaults');
  change(reusableDefaults, 102);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(reusableDefaults, 'credential: "configured", en'), ["enabled"]);
  assert.deepEqual(await labels(reusableDefaults, "enabled: "), ["false", "true"]);

  const badUseOption = reusableDefaults.replace("  storage embedded",
    '  use_options primary_read_warning?: "false"\n  storage embedded');
  change(badUseOption, 103);
  const useOptionErrors = await diagnostics();
  assert.deepEqual(useOptionErrors.map(item => [item.severity, highlight(badUseOption, item)]),
    [[1, '"false"']]);
  assert.match(useOptionErrors[0].message, /invalid value for :primary_read_warning\? option/);
  change(badUseOption.replace('primary_read_warning?: "false"', "primary_read_warning?: false"), 104);
  assert.deepEqual(await diagnostics(), []);

  const explicitProviders = source.replace("  storage ets",
    "  use_options data_layer: Ash.DataLayer.Ets, extensions: [Ash.SparkFile.StateMachine]");
  change(explicitProviders, 105);
  assert.deepEqual((await diagnostics()).filter(item => item.severity === 1), []);
  const providerNames = await labels(explicitProviders, "extensions: [");
  assert(providerNames.includes("Ash.SparkFile.StateMachine"));
  assert(!providerNames.includes("Ash.DataLayer.Ets"));
  const layerNames = await labels(explicitProviders, "data_layer: ");
  assert(layerNames.includes("Ash.DataLayer.Ets"));
  assert(!layerNames.includes("Ash.SparkFile.StateMachine"));

  const wrongProviders = explicitProviders.replace(
    "extensions: [Ash.SparkFile.StateMachine]",
    "extensions: [Ash.SparkFile.StateMachine, SparkIntegration.MissingProvider], simple_notifiers: [Ash.DataLayer.Ets]"
  );
  change(wrongProviders, 106);
  const providerIssues = (await diagnostics()).filter(item => item.message.startsWith("Provider "));
  assert.deepEqual(providerIssues.map(item => [item.severity, highlight(wrongProviders, item)]),
    [[1, "SparkIntegration.MissingProvider"], [2, "Ash.DataLayer.Ets"]]);
  change(explicitProviders, 107);
  assert.deepEqual((await diagnostics()).filter(item => item.message.startsWith("Provider ")), []);

  const typedLiteral = [
    "spark 1", "resource SparkExamples.Integration.TypedLiteral do", "  storage embedded",
    "  attributes do", "    attribute :precision, :integer", "  end",
    "  calculations do",
    '    calculate :rounded, :float, expr(round(date("2026-12-04"), ref(:precision)))',
    "  end", "end", ""
  ].join("\n");
  change(typedLiteral, 108);
  const literalErrors = await diagnostics();
  assert.deepEqual(literalErrors.map(item => [item.severity, highlight(typedLiteral, item)]),
    [[1, 'date("2026-12-04")']]);
  assert.deepEqual(await labels(typedLiteral, 'round(date("2026-12-04"), ref(:'), []);

  const validLiteral = typedLiteral.replace('date("2026-12-04")', 'decimal("1.2")');
  change(validLiteral, 109);
  assert.deepEqual(await diagnostics(), []);
  assert.deepEqual(await labels(validLiteral, 'round(decimal("1.2"), ref(:'), [":precision"]);

  const paginationRecovery = [
    "spark 1", "resource SparkExamples.Integration.PaginationBad do", "  storage embedded",
    "  actions do", "    read :list do",
    "      pagination offset?: true, default_limit: 0",
    "    end", "  end", "end",
    "resource SparkExamples.Integration.PaginationReady do", "  storage embedded",
    "  actions do", "    read :list do",
    "      pagination offset?: true, default_limit: 2",
    "    end", "  end", "end", ""
  ].join("\n");
  change(paginationRecovery, 110);
  const recoveryErrors = await diagnostics();
  assert.deepEqual(recoveryErrors.map(item => [item.severity, highlight(paginationRecovery, item)]),
    [[1, "0"]]);
  assert.match(recoveryErrors[0].message, /expected positive integer/);

  change(paginationRecovery.replace("default_limit: 0", "default_limit: 1"), 111);
  assert.deepEqual(await diagnostics(), []);

  change(validLiteral, 112);
  assert.deepEqual(await diagnostics(), []);
  assert((await labels(validLiteral, "round(dec")).includes("decimal"));
  const decimalInfo = await hover(validLiteral, "round(decimal");
  assert.equal(highlight(validLiteral, decimalInfo), "decimal");
  assert(decimalInfo.contents.some(content =>
    (typeof content === "string" ? content : content.value).includes("An exact decimal number")));

  const parentScopes = [
    "spark 1",
    "resource SparkExamples.Integration.ScopePost do", "  storage embedded",
    "  attributes do", "    attribute :title, :string", "  end",
    "  relationships do", "    has_many :comments, SparkExamples.Integration.ScopeComment", "  end",
    "  aggregates do", "    count :comments_count, :comments do",
    "      join_filter :comments, expr(text != parent(title))",
    "    end", "  end", "end",
    "resource SparkExamples.Integration.ScopeComment do", "  storage embedded",
    "  attributes do", "    attribute :text, :string", "  end", "end", ""
  ].join("\n");
  change(parentScopes, 113);
  await diagnostics();
  assert((await labels(parentScopes, "text != par")).includes("parent"));
  const parentInfo = await hover(parentScopes, "text != parent");
  assert.equal(highlight(parentScopes, parentInfo), "parent");
  assert(parentInfo.contents.some(content =>
    (typeof content === "string" ? content : content.value).includes("resource before that relationship hop")));

  await ask("shutdown");
  send({method: "exit"});
}

const timer = setTimeout(() => {
  console.error("Timed out waiting for the packaged language server at buffer version",
    lastBufferVersion, queue);
  server.kill();
  process.exitCode = 1;
}, 75000);

check().then(() => {
  console.log("Packaged LSP verified active AshStateMachine helpers, arguments, expression completion, and precise diagnostics. Registered extension and Reactor middleware section hover, completion, diagnostics, registration conflicts, and interface aggregate filters, pagination, expression sorts, and calculations passed.");
}).catch(error => {
  console.error(error);
  process.exitCode = 1;
  server.kill();
}).finally(() => clearTimeout(timer));
