import assert from "node:assert/strict";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { evaluateSnapshot, haveSnapshot } from "./bicep-snapshot.mjs";

const read = (path) => readFileSync(new URL(`../${path}`, import.meta.url), "utf8");
const module = read("modules/observability.bicep");
const params = read("environments/prod.observability.bicepparam");
const code = (text) => text.replace(/^\s*\/\/.*$/gm, "");
const manifest = JSON.parse(read("safety/manifest.json"));
const entry = manifest.deployments.observability;
const key = (r) => `${r.type}|${r.name}`.toLowerCase();

// Evaluated offline once (no deployment, no Azure call), like studioapi.test.mjs. Tests that need it skip when neither
// `az bicep snapshot` nor the Bicep CLI is installed.
let rendered;
function render() {
  if (rendered) return rendered;
  const dir = mkdtempSync(join(tmpdir(), "observability-"));
  try {
    mkdirSync(join(dir, "modules"));
    mkdirSync(join(dir, "environments"));
    cpSync(new URL("../modules/observability.bicep", import.meta.url), join(dir, "modules", "observability.bicep"));
    const file = join(dir, "environments", "prod.observability.bicepparam");
    writeFileSync(file, params);
    const result = evaluateSnapshot(file, { subscription: manifest.scope.subscriptionId, resourceGroup: manifest.scope.resourceGroup });
    assert.ok(result.ok, result.error);
    rendered = result.resources;
    return rendered;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("alerts go to the subscription's Owner role; no e-mail address is in Git", () => {
  assert.match(module, /var ownerRoleId = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635'/, "the built-in Owner role");
  assert.match(module, /armRoleReceivers: \[\s*\{\s*name: 'Subscription owners'\s*roleId: ownerRoleId/);
  assert.match(code(params), /^param additionalAlertEmails = \[\]$/m);
  assert.doesNotMatch(code(params), /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/, "an e-mail address in the parameter file");
});

test("4xx is never alerted on: the Always On pings make most of the Data API's requests 404", () => {
  assert.doesNotMatch(module, /Http4xx|Http404/);
  assert.match(module, /metricName: 'Http5xx'/);
});

test("Health check is alerted on exactly where the site modules turn it on", () => {
  const sites = [...code(params).matchAll(/\{ key: '([^']+)', healthCheck: (true|false) \}/g)].map((m) => [m[1], m[2] === "true"]);
  assert.deepEqual(sites.map(([k]) => k).sort(), ["admin", "auth-api", "data-api", "studio", "studio-api"]);
  const on = Object.fromEntries(sites);
  const studioApiOn = /^param studioHealthCheckEnabled = (true|false)$/m.exec(code(read("environments/prod.studioapi.bicepparam")))?.[1] === "true";
  const dataApiOn = /^param dataApiHealthCheckEnabled = (true|false)$/m.exec(code(read("environments/prod.bicepparam")))?.[1] === "true";
  assert.equal(on["studio-api"], studioApiOn, "prod.studioapi.bicepparam studioHealthCheckEnabled");
  assert.equal(on["data-api"], dataApiOn, "prod.bicepparam dataApiHealthCheckEnabled");
  for (const k of ["admin", "auth-api", "studio"]) assert.equal(on[k], false, `${k} has no Health check path`);
});

test("this deployment owns the diagnostic settings it creates: no other template declares them", () => {
  const appservice = read("modules/appservice.bicep");
  assert.equal((appservice.match(/Microsoft\.Insights\/diagnosticSettings@/g) ?? []).length, 1, "appservice.bicep declares only the Data API's");
  assert.match(appservice, /scope: dataApi\n/);
  for (const file of ["main.bicep", "modules/keyvault.bicep", "modules/mysql.bicep", "modules/monitoring.bicep"]) {
    assert.doesNotMatch(read(file), /diagnosticSettings/, `${file} must not declare a diagnostic setting`);
  }
});

test("the manifest entry is the reviewed one: template, parameters, no secrets, no MySQL server policy", () => {
  assert.equal(entry.template, "Infrastructure/modules/observability.bicep");
  assert.equal(entry.parameters, "Infrastructure/environments/prod.observability.bicepparam");
  assert.deepEqual(entry.secureEnvironment, []);
  assert.equal(entry.mysqlServer, undefined, "the server itself is not written, only two of its parameters");
  assert.deepEqual(entry.allowedNewSettings, {});
  assert.deepEqual(entry.allowedRemovedSettings, {});
});

test("rendered: nothing that restarts an app, and no MySQL server write", { skip: !haveSnapshot }, () => {
  for (const r of render()) {
    assert.doesNotMatch(r.type, /^Microsoft\.Web\//i, `${r.type} ${r.name}: this deployment must not write a site, its settings or the plan`);
    assert.notEqual(r.type.toLowerCase(), "microsoft.dbformysql/flexibleservers", "the MySQL server itself is never written here");
  }
  const configs = render().filter((r) => /flexibleServers\/configurations$/i.test(r.type));
  assert.deepEqual(configs.map((r) => [r.name, r.properties.value]).sort(), [
    ["mysql-invi-prod-001/long_query_time", "2"],
    ["mysql-invi-prod-001/slow_query_log", "ON"],
  ]);
});

test("rendered: the manifest approves exactly what the template sends", { skip: !haveSnapshot }, () => {
  const resources = render();
  assert.deepEqual(resources.map(key).sort(), entry.touches.map(key).sort(), "touches must list every resource, and nothing else");
  const created = resources.filter((r) => !/flexibleServers\/configurations$/i.test(r.type));
  assert.deepEqual(created.map(key).sort(), entry.allowedCreates.map(key).sort(), "allowedCreates must list every new resource");
  for (const c of entry.allowedCreates) assert.ok(!c.name.includes("*"), `${c.name}: exact names only`);
  // The two parameters change only by the exact, reviewed transition.
  const transitions = entry.allowedChanges.map((c) => [c.resource, c.property, c.before, c.after]).sort();
  assert.deepEqual(transitions, [
    ["mysql-invi-prod-001/long_query_time", "properties.source", "system-default", "user-override"],
    ["mysql-invi-prod-001/long_query_time", "properties.value", "10", "2"],
    ["mysql-invi-prod-001/slow_query_log", "properties.source", "system-default", "user-override"],
    ["mysql-invi-prod-001/slow_query_log", "properties.value", "OFF", "ON"],
  ]);
});

test("rendered: every alert notifies the one action group", { skip: !haveSnapshot }, () => {
  const resources = render();
  const group = resources.find((r) => r.type === "Microsoft.Insights/actionGroups");
  assert.equal(group.name, "ag-invi-prod-001");
  const alerts = resources.filter((r) => /^Microsoft\.Insights\/(metricAlerts|scheduledQueryRules)$/.test(r.type));
  assert.ok(alerts.length >= 15, `found ${alerts.length} alerts`);
  for (const a of alerts) {
    const targets = a.type.endsWith("metricAlerts") ? a.properties.actions.map((x) => x.actionGroupId) : a.properties.actions.actionGroups;
    assert.deepEqual(targets, [group.id], `${a.name} does not notify ${group.name}`);
    assert.equal(a.properties.enabled, true, `${a.name} is disabled`);
  }
});

test("rendered: availability is tested from outside, and two of three locations must fail", { skip: !haveSnapshot }, () => {
  const resources = render();
  const tests = resources.filter((r) => r.type === "Microsoft.Insights/webtests");
  assert.deepEqual(tests.map((t) => t.properties.Request.RequestUrl).sort(), [
    "https://api.cetchapp.com/v1/extras/ready",
    "https://invi.lol/",
    "https://studio.invi.lol/api/health?deep=1",
  ]);
  for (const t of tests) {
    assert.equal(t.kind, "standard");
    assert.equal(t.properties.Locations.length, 3);
    assert.equal(t.properties.ValidationRules.ExpectedHttpStatusCode, 200);
    assert.equal(t.properties.ValidationRules.SSLCheck, true);
    assert.ok(Object.keys(t.tags).some((k) => /^hidden-link:.*\/components\/appi-invi-prod-001$/.test(k)), `${t.name} is not linked to the shared Application Insights resource`);
  }
  const frequency = tests[0].properties.Frequency;
  for (const a of resources.filter((r) => /^alert-invi-availability-/.test(r.name))) {
    assert.equal(a.properties.criteria.failedLocationCount, 2);
    // The locations run at different times: the window has to cover a whole test cycle, or two failures never coincide.
    assert.ok(Number(/^PT(\d+)M$/.exec(a.properties.windowSize)[1]) * 60 >= frequency, `${a.name}: window ${a.properties.windowSize} shorter than ${frequency}s`);
  }
});

test("rendered: the shared Application Insights resource is workspace-based in the existing workspace", { skip: !haveSnapshot }, () => {
  const appi = render().find((r) => r.type === "Microsoft.Insights/components");
  assert.equal(appi.name, "appi-invi-prod-001");
  assert.equal(appi.properties.IngestionMode, "LogAnalytics");
  assert.match(appi.properties.WorkspaceResourceId, /\/workspaces\/log-invi-prod-001$/);
});

// After the first deployment (2026-12-10) the post-deployment gate failed on two what-if entries that were no change at all.
test("rendered: each diagnostic setting declares the destination type Azure reports back, so what-if sees no removal", { skip: !haveSnapshot }, () => {
  const destination = Object.fromEntries(
    render().filter((r) => r.type === "Microsoft.Insights/diagnosticSettings").map((r) => [r.name, r.properties.logAnalyticsDestinationType ?? null]),
  );
  assert.deepEqual(destination, {
    "diag-app-invi-auth-api-prod-001": null, // App Service reports none
    "diag-kv-invi-prod-001": "Dedicated",
    "diag-mysql-invi-prod-001": "AzureDiagnostics", // set by Azure for this server when left out
  });
});

test("the workbook's content is platform noise only as a Create of serializedData (a GET leaves it out)", () => {
  const rules = manifest.noise.filter((n) => n.type === "Microsoft.Insights/workbooks");
  assert.equal(rules.length, 1);
  assert.deepEqual(rules[0].ops, ["Create"], "a Modify or Delete of the content is never noise");
  assert.deepEqual(rules[0].paths, ["properties.serializedData"], "nothing else of a workbook is noise");
  assert.match(rules[0].why, /canFetchContent/);
});

test("rendered: the workbook is valid JSON and every query reads the workspace", { skip: !haveSnapshot }, () => {
  const workbook = render().find((r) => r.type === "Microsoft.Insights/workbooks");
  assert.equal(workbook.properties.displayName, "Invi prod");
  const data = JSON.parse(workbook.properties.serializedData);
  assert.match(data.fallbackResourceIds[0], /\/workspaces\/log-invi-prod-001$/);
  const queries = data.items.filter((i) => i.type === 3);
  assert.ok(queries.length >= 8);
  for (const q of queries) {
    assert.match(q.content.crossComponentResources[0], /\/workspaces\/log-invi-prod-001$/i, q.name);
    assert.equal(q.content.timeContextFromParameter, "TimeRange", q.name);
    // An empty tile says what it means; the portal's own "The query returned no results" reads as broken.
    assert.match(q.content.noDataMessage ?? "", /^Ingen .+ i valgt tidsrom\.$/, q.name);
  }
  const availability = queries.find((q) => q.name === "availability");
  assert.deepEqual(availability.content.chartSettings.ySettings, { min: 0, max: 100 }, "uptime is a percentage");
  assert.equal(queries.find((q) => q.name === "slow-queries").content.noDataMessage, "Ingen spørringer over 2 sekunder i valgt tidsrom.");
});
