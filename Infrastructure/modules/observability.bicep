targetScope = 'resourceGroup'

// Monitoring of the whole production environment in one place (docs/observability.md):
//   - one shared Application Insights resource (appi-invi-prod-001) in the existing Log Analytics workspace. The apps move to
//     it in phase 2, one deployment each; until then it carries only the availability tests
//   - one action group: e-mail to the subscription's Owner role, so no address is in Git
//   - alerts: availability, HTTP 5xx and Health check per app, the shared plan, MySQL, exception spikes and the daily cap
//   - the diagnostic settings that were missing: Auth API, Key Vault (audit) and MySQL (slow query log)
//   - one workbook, "Invi prod", over the workspace
//
// It writes no App Settings and no site configuration, so no app restarts. The workspace, the plan, the sites, the vault and
// the MySQL server are references only. The alerts read the workspace by AppRoleName (the site name), not a particular
// Application Insights resource, so they work before and after the apps move to the shared resource.

@description('Workload name')
param workloadName string

@description('Deployment environment')
param environment string

@description('Resource instance number')
param instance string

@description('Azure region')
param location string

@description('Common resource tags')
param tags object

@description('The App Service sites to alert on, by the middle of their name (app-<workload>-<key>-<env>-<instance>). healthCheck: the site has App Service Health check on, so its HealthCheckStatus metric is alerted on')
param sites {
  key: string
  healthCheck: bool
}[]

@description('Public URLs tested from outside (standard availability tests). Each must answer 200')
param availabilityTests {
  key: string
  displayName: string
  url: string
}[]

@description('Seconds between runs of each availability test from each location: 300, 600 or 900. Every run is billed')
@allowed([
  300
  600
  900
])
param availabilityFrequencySeconds int = 900

@description('Locations the availability tests run from. An alert fires when availabilityFailedLocations of them fail within the window')
param availabilityLocations string[]

@description('How many locations must fail before the availability alert fires')
@minValue(1)
param availabilityFailedLocations int = 2

@description('HTTP 5xx responses per app within 15 minutes that raise an alert')
@minValue(1)
param http5xxThreshold int = 5

@description('Exceptions per app within 15 minutes that raise an alert')
@minValue(1)
param exceptionThreshold int = 20

@description('MySQL slow query log (slow_query_log). false with slowQueryThresholdSeconds = 10 is the server default, the rollback')
param slowQueryLogEnabled bool = true

@description('MySQL slow query log threshold in seconds (long_query_time)')
@minValue(1)
param slowQueryThresholdSeconds int = 2

@description('E-mail addresses that get alerts in addition to the subscription Owner role. Empty by default: the Owner role is the recipient')
param additionalAlertEmails string[] = []

var appInsightsName = 'appi-${workloadName}-${environment}-${instance}'
var actionGroupName = 'ag-${workloadName}-${environment}-${instance}'
var logAnalyticsName = 'log-${workloadName}-${environment}-${instance}'
var appServicePlanName = 'asp-${workloadName}-${environment}-${instance}'
var keyVaultName = 'kv-${workloadName}-${environment}-${instance}'
var mysqlServerName = 'mysql-${workloadName}-${environment}-${instance}'
var authApiName = 'app-${workloadName}-auth-api-${environment}-${instance}'

// Built-in role Owner. Azure Monitor e-mails the users assigned this role directly on the subscription (not through a group).
var ownerRoleId = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635'

// Fixed, so the manifest can name the workbook (a workbook's resource name must be a GUID).
var workbookId = 'de03b6c6-d33a-45f5-b16e-47c831cf5186'

var siteNames = [for s in sites: 'app-${workloadName}-${s.key}-${environment}-${instance}']
var healthCheckSites = filter(sites, s => s.healthCheck)

// ---- references -----------------------------------------------------------------------------------------------------------

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2025-02-01' existing = {
  name: logAnalyticsName
}

resource appServicePlan 'Microsoft.Web/serverfarms@2024-11-01' existing = {
  name: appServicePlanName
}

resource site 'Microsoft.Web/sites@2024-11-01' existing = [
  for name in siteNames: {
    name: name
  }
]

resource healthCheckSite 'Microsoft.Web/sites@2024-11-01' existing = [
  for s in healthCheckSites: {
    name: 'app-${workloadName}-${s.key}-${environment}-${instance}'
  }
]

resource authApi 'Microsoft.Web/sites@2024-11-01' existing = {
  name: authApiName
}

resource keyVault 'Microsoft.KeyVault/vaults@2024-11-01' existing = {
  name: keyVaultName
}

resource mysqlServer 'Microsoft.DBforMySQL/flexibleServers@2024-12-30' existing = {
  name: mysqlServerName
}

// ---- the shared Application Insights resource -----------------------------------------------------------------------------

// Same shape as the five per-app resources. Creating it also makes Azure add a "Failure Anomalies" smart detection rule outside
// this template (it did so for every existing one).
resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: appInsightsName
  location: location
  tags: tags
  kind: 'web'

  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logAnalytics.id
    IngestionMode: 'LogAnalytics'

    publicNetworkAccessForIngestion: 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
  }
}

// ---- who is told ----------------------------------------------------------------------------------------------------------

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: actionGroupName
  location: 'global'
  tags: tags

  properties: {
    groupShortName: '${workloadName}-${environment}'
    enabled: true
    armRoleReceivers: [
      {
        name: 'Subscription owners'
        roleId: ownerRoleId
        useCommonAlertSchema: true
      }
    ]
    emailReceivers: [
      for (address, i) in additionalAlertEmails: {
        name: 'email-${i}'
        emailAddress: address
        useCommonAlertSchema: true
      }
    ]
  }
}

// ---- availability, tested from outside ------------------------------------------------------------------------------------

// Standard tests (URL ping tests are being retired). TLS is checked too: an alert also fires 7 days before a certificate expires.
resource webTest 'Microsoft.Insights/webtests@2022-06-15' = [
  for t in availabilityTests: {
    name: 'webtest-${workloadName}-${t.key}-${environment}-${instance}'
    location: location
    tags: union(tags, { 'hidden-link:${appInsights.id}': 'Resource' })
    kind: 'standard'

    properties: {
      SyntheticMonitorId: 'webtest-${workloadName}-${t.key}-${environment}-${instance}'
      Name: t.displayName
      Description: 'GET ${t.url} must answer 200'
      Enabled: true
      Frequency: availabilityFrequencySeconds
      Timeout: 30
      Kind: 'standard'
      RetryEnabled: true
      Locations: [for l in availabilityLocations: { Id: l }]
      Request: {
        RequestUrl: t.url
        HttpVerb: 'GET'
        ParseDependentRequests: false
      }
      ValidationRules: {
        ExpectedHttpStatusCode: 200
        IgnoreHttpStatusCode: false
        SSLCheck: true
        SSLCertRemainingLifetimeCheck: 7
      }
    }
  }
]

resource availabilityAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = [
  for (t, i) in availabilityTests: {
    name: 'alert-${workloadName}-availability-${t.key}-${environment}-${instance}'
    location: 'global'
    tags: union(tags, {
      'hidden-link:${appInsights.id}': 'Resource'
      'hidden-link:${webTest[i].id}': 'Resource'
    })

    properties: {
      description: '${t.displayName} failed from ${availabilityFailedLocations} or more test locations'
      severity: 1
      enabled: true
      scopes: [
        webTest[i].id
        appInsights.id
      ]
      // The window covers one full test cycle: the locations run at different times.
      evaluationFrequency: 'PT5M'
      windowSize: 'PT15M'
      criteria: {
        'odata.type': 'Microsoft.Azure.Monitor.WebtestLocationAvailabilityCriteria'
        webTestId: webTest[i].id
        componentId: appInsights.id
        failedLocationCount: availabilityFailedLocations
      }
      autoMitigate: true
      actions: [
        {
          actionGroupId: actionGroup.id
        }
      ]
    }
  }
]

// ---- the apps -------------------------------------------------------------------------------------------------------------

// Http5xx counts what the App Service front end returned, so it also sees 502/503 while an app is down or restarting. 4xx is
// left out on purpose: the Always On pings and scanners make most of the Data API's requests 404 on GET /.
resource http5xxAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = [
  for (s, i) in sites: {
    name: 'alert-${workloadName}-http5xx-${s.key}-${environment}-${instance}'
    location: 'global'
    tags: tags

    properties: {
      description: 'More than ${http5xxThreshold} HTTP 5xx responses from ${siteNames[i]} in 15 minutes'
      severity: 2
      enabled: true
      scopes: [
        site[i].id
      ]
      evaluationFrequency: 'PT5M'
      windowSize: 'PT15M'
      criteria: {
        'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
        allOf: [
          {
            criterionType: 'StaticThresholdCriterion'
            name: 'Http5xx'
            metricNamespace: 'Microsoft.Web/sites'
            metricName: 'Http5xx'
            operator: 'GreaterThan'
            threshold: http5xxThreshold
            timeAggregation: 'Total'
          }
        ]
      }
      autoMitigate: true
      actions: [
        {
          actionGroupId: actionGroup.id
        }
      ]
    }
  }
]

resource healthCheckAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = [
  for (s, i) in healthCheckSites: {
    name: 'alert-${workloadName}-healthcheck-${s.key}-${environment}-${instance}'
    location: 'global'
    tags: tags

    properties: {
      description: 'App Service Health check of ${healthCheckSite[i].name} reports the instance unhealthy'
      severity: 1
      enabled: true
      scopes: [
        healthCheckSite[i].id
      ]
      evaluationFrequency: 'PT5M'
      windowSize: 'PT15M'
      criteria: {
        'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
        allOf: [
          {
            criterionType: 'StaticThresholdCriterion'
            name: 'HealthCheckStatus'
            metricNamespace: 'Microsoft.Web/sites'
            metricName: 'HealthCheckStatus'
            operator: 'LessThan'
            threshold: 100
            timeAggregation: 'Average'
          }
        ]
      }
      autoMitigate: true
      actions: [
        {
          actionGroupId: actionGroup.id
        }
      ]
    }
  }
]

// One rule for every app: a row per exception, counted per AppRoleName (one alert per app). The baseline is a few a week; the
// MySqlException storm of 10-14 November 2026 was about 100 per 15 minutes.
resource exceptionAlert 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = {
  name: 'alert-${workloadName}-exceptions-${environment}-${instance}'
  location: location
  tags: tags
  kind: 'LogAlert'

  properties: {
    displayName: 'alert-${workloadName}-exceptions-${environment}-${instance}'
    description: 'More than ${exceptionThreshold} exceptions from one app in 15 minutes'
    severity: 2
    enabled: true
    scopes: [
      logAnalytics.id
    ]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT15M'
    criteria: {
      allOf: [
        {
          query: 'AppExceptions\n| project TimeGenerated, AppRoleName'
          timeAggregation: 'Count'
          dimensions: [
            {
              name: 'AppRoleName'
              operator: 'Include'
              values: [
                '*'
              ]
            }
          ]
          operator: 'GreaterThan'
          threshold: exceptionThreshold
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    autoMitigate: true
    actions: {
      actionGroups: [
        actionGroup.id
      ]
    }
  }
}

// ---- the shared plan ------------------------------------------------------------------------------------------------------

// Five sites share one P0v3 instance; memory is the tight resource (about 66% on average, short peaks above 90%).
var planAlerts = [
  { key: 'cpu', metric: 'CpuPercentage', threshold: 80, text: 'CPU of the shared App Service plan above 80% for 15 minutes' }
  { key: 'memory', metric: 'MemoryPercentage', threshold: 85, text: 'Memory of the shared App Service plan above 85% for 15 minutes' }
]

resource planAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = [
  for a in planAlerts: {
    name: 'alert-${workloadName}-plan-${a.key}-${environment}-${instance}'
    location: 'global'
    tags: tags

    properties: {
      description: a.text
      severity: 2
      enabled: true
      scopes: [
        appServicePlan.id
      ]
      evaluationFrequency: 'PT5M'
      windowSize: 'PT15M'
      criteria: {
        'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
        allOf: [
          {
            criterionType: 'StaticThresholdCriterion'
            name: a.metric
            metricNamespace: 'Microsoft.Web/serverfarms'
            metricName: a.metric
            operator: 'GreaterThan'
            threshold: a.threshold
            timeAggregation: 'Average'
          }
        ]
      }
      autoMitigate: true
      actions: [
        {
          actionGroupId: actionGroup.id
        }
      ]
    }
  }
]

// ---- MySQL ----------------------------------------------------------------------------------------------------------------

// Baseline (7 days to 2026-12-10): CPU about 2%, storage about 3%, at most 39 of 341 connections, CPU credits full (636).
// On Burstable the credits running out is what throttles the server, before CPU percent says anything.
var mysqlAlerts = [
  { key: 'cpu', metric: 'cpu_percent', operator: 'GreaterThan', threshold: 80, aggregation: 'Average', text: 'MySQL CPU above 80% for 15 minutes' }
  { key: 'storage', metric: 'storage_percent', operator: 'GreaterThan', threshold: 80, aggregation: 'Maximum', text: 'MySQL storage above 80%' }
  { key: 'connections', metric: 'active_connections', operator: 'GreaterThan', threshold: 250, aggregation: 'Maximum', text: 'More than 250 active MySQL connections (the server allows 341)' }
  { key: 'cpu-credits', metric: 'cpu_credits_remaining', operator: 'LessThan', threshold: 100, aggregation: 'Minimum', text: 'MySQL Burstable CPU credits nearly used up (below 100)' }
]

resource mysqlAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = [
  for a in mysqlAlerts: {
    name: 'alert-${workloadName}-mysql-${a.key}-${environment}-${instance}'
    location: 'global'
    tags: tags

    properties: {
      description: a.text
      severity: 2
      enabled: true
      scopes: [
        mysqlServer.id
      ]
      evaluationFrequency: 'PT5M'
      windowSize: 'PT15M'
      criteria: {
        'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
        allOf: [
          {
            criterionType: 'StaticThresholdCriterion'
            name: a.metric
            metricNamespace: 'Microsoft.DBforMySQL/flexibleServers'
            metricName: a.metric
            operator: a.operator
            threshold: a.threshold
            timeAggregation: a.aggregation
          }
        ]
      }
      autoMitigate: true
      actions: [
        {
          actionGroupId: actionGroup.id
        }
      ]
    }
  }
]

// Slow query log on the live server. Both are dynamic parameters: no restart. Written one after the other, since the server
// takes one configuration change at a time.
resource slowQueryLog 'Microsoft.DBforMySQL/flexibleServers/configurations@2024-12-30' = {
  parent: mysqlServer
  name: 'slow_query_log'
  properties: {
    value: slowQueryLogEnabled ? 'ON' : 'OFF'
    source: 'user-override'
  }
}

resource longQueryTime 'Microsoft.DBforMySQL/flexibleServers/configurations@2024-12-30' = {
  parent: mysqlServer
  name: 'long_query_time'
  properties: {
    value: string(slowQueryThresholdSeconds)
    source: 'user-override'
  }
  dependsOn: [
    slowQueryLog
  ]
}

// ---- the workspace itself -------------------------------------------------------------------------------------------------

// When the daily cap is reached, ingestion stops for the rest of the day: exactly when the logs are needed.
resource dailyCapAlert 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = {
  name: 'alert-${workloadName}-log-cap-${environment}-${instance}'
  location: location
  tags: tags
  kind: 'LogAlert'

  properties: {
    displayName: 'alert-${workloadName}-log-cap-${environment}-${instance}'
    description: 'The daily ingestion cap of ${logAnalyticsName} was reached: data is dropped until the cap resets'
    severity: 3
    enabled: true
    scopes: [
      logAnalytics.id
    ]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT15M'
    criteria: {
      allOf: [
        {
          query: '_LogOperation\n| where Category =~ "Ingestion"\n| where Detail has "OverQuota"'
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    autoMitigate: true
    actions: {
      actionGroups: [
        actionGroup.id
      ]
    }
  }
}

// ---- logs that were missing -----------------------------------------------------------------------------------------------

// The Auth API was the only app without one. Same categories as the admin app and the Studio apps, without Easy Auth.
// main.bicep must not declare a diagnostic setting for the Auth API: this deployment owns it.
resource authApiDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-${authApiName}'
  scope: authApi

  properties: {
    workspaceId: logAnalytics.id
    logs: [
      for category in [
        'AppServicePlatformLogs'
        'AppServiceHTTPLogs'
        'AppServiceConsoleLogs'
        'AppServiceAuditLogs'
      ]: {
        category: category
        enabled: true
      }
    ]
  }
}

// Who read which secret, and every denied request, in the AZKVAuditLogs table.
resource keyVaultDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-${keyVaultName}'
  scope: keyVault

  properties: {
    workspaceId: logAnalytics.id
    logAnalyticsDestinationType: 'Dedicated'
    logs: [
      {
        category: 'AuditEvent'
        enabled: true
      }
    ]
  }
}

// Queries slower than long_query_time, in AzureDiagnostics (Category MySqlSlowLogs). The destination type is the value Azure
// sets for this server and reports back; left out, every later what-if reports it as removed (seen 2026-12-10, first deploy).
resource mysqlDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-${mysqlServerName}'
  scope: mysqlServer

  properties: {
    workspaceId: logAnalytics.id
    logAnalyticsDestinationType: 'AzureDiagnostics'
    logs: [
      {
        category: 'MySqlSlowLogs'
        enabled: true
      }
    ]
  }
}

// ---- one place to look ----------------------------------------------------------------------------------------------------

var workspaceScope = [
  logAnalytics.id
]

// noData is what an empty tile says instead of the portal's "The query returned no results", which reads as broken when it
// means nothing went wrong. settings adds item keys, such as chartSettings.
func kqlTile(name string, title string, query string, visualization string, width string, workspace string[], noData string, settings object) object => {
  type: 3
  name: name
  customWidth: width
  content: union({
    version: 'KqlItem/1.0'
    title: title
    query: query
    size: 0
    timeContextFromParameter: 'TimeRange'
    queryType: 0
    resourceType: 'microsoft.operationalinsights/workspaces'
    crossComponentResources: workspace
    visualization: visualization
    noDataMessage: noData
  }, settings)
}

func metricTile(name string, title string, resourceType string, resourceId string, metrics string[], width string) object => {
  type: 10
  name: name
  customWidth: width
  content: {
    chartId: name
    version: 'MetricsItem/2.0'
    size: 0
    chartType: 2
    resourceType: resourceType
    metricScope: 0
    resourceIds: [
      resourceId
    ]
    timeContextFromParameter: 'TimeRange'
    timeContext: {
      durationMs: 86400000
    }
    metrics: map(metrics, m => {
      namespace: resourceType
      metric: '${resourceType}--${m}'
      aggregation: 4
    })
    title: title
  }
}

var workbookItems = [
  {
    type: 1
    name: 'intro'
    content: {
      json: '## Invi prod\nAlle appene, databasen og varslene på ett sted. Data fra `${logAnalyticsName}`. `GET /` (Always On-ping) og helsesjekker er holdt utenfor forespørselstallene. Se docs/observability.md.'
    }
  }
  {
    type: 9
    name: 'parameters'
    content: {
      version: 'KqlParameterItem/1.0'
      style: 'pills'
      queryType: 0
      resourceType: 'microsoft.operationalinsights/workspaces'
      parameters: [
        {
          id: '9f1c2d7e-3b4a-4c5d-8e6f-7a8b9c0d1e2f'
          version: 'KqlParameterItem/1.0'
          name: 'TimeRange'
          label: 'Tidsrom'
          type: 4
          isRequired: true
          value: {
            durationMs: 86400000
          }
          typeSettings: {
            allowCustom: true
            selectableValues: [
              { durationMs: 3600000 }
              { durationMs: 14400000 }
              { durationMs: 86400000 }
              { durationMs: 604800000 }
              { durationMs: 2592000000 }
            ]
          }
        }
      ]
    }
  }
  kqlTile('apps', 'Appene', '''
AppRequests
| where Name != "GET /" and Name !has "health"
| summarize ['Forespørsler'] = count(), ['5xx'] = countif(toint(ResultCode) >= 500), ['4xx'] = countif(toint(ResultCode) between (400 .. 499)), ['p95 ms'] = round(percentile(DurationMs, 95), 0) by App = AppRoleName
| join kind=leftouter (AppExceptions | summarize Unntak = count() by App = AppRoleName) on App
| project App, ['Forespørsler'], ['5xx'], ['4xx'], Unntak = coalesce(Unntak, 0), ['p95 ms']
| order by App asc
''', 'table', '100', workspaceScope, 'Ingen forespørsler i valgt tidsrom.', {})
  kqlTile('availability', 'Oppetid fra utsiden (%)', '''
AppAvailabilityResults
| summarize ['Oppetid %'] = round(100.0 * countif(Success == true) / count(), 1) by bin(TimeGenerated, {TimeRange:grain}), Name
''', 'timechart', '50', workspaceScope, 'Ingen testresultater i valgt tidsrom.', {
    chartSettings: {
      ySettings: {
        min: 0
        max: 100
      }
    }
  })
  kqlTile('http5xx', 'HTTP 5xx per app', '''
AppRequests
| where toint(ResultCode) >= 500
| summarize Antall = count() by bin(TimeGenerated, {TimeRange:grain}), AppRoleName
''', 'timechart', '50', workspaceScope, 'Ingen 5xx-svar i valgt tidsrom.', {})
  kqlTile('exceptions', 'Unntak per app', '''
AppExceptions
| summarize Antall = count() by bin(TimeGenerated, {TimeRange:grain}), AppRoleName
''', 'timechart', '50', workspaceScope, 'Ingen unntak i valgt tidsrom.', {})
  kqlTile('top-exceptions', 'Hyppigste unntak', '''
AppExceptions
| summarize Antall = count(), Sist = max(TimeGenerated) by App = AppRoleName, ExceptionType, Melding = substring(OuterMessage, 0, 200)
| top 20 by Antall
''', 'table', '50', workspaceScope, 'Ingen unntak i valgt tidsrom.', {})
  kqlTile('dependencies', 'Kall som feilet (avhengigheter)', '''
AppDependencies
| where Success == false
| summarize Antall = count(), Sist = max(TimeGenerated) by App = AppRoleName, Target, ResultCode
| top 20 by Antall
''', 'table', '50', workspaceScope, 'Ingen feilede kall i valgt tidsrom.', {})
  kqlTile('platform', 'Plattformfeil (oppstart, container)', '''
AppServicePlatformLogs
| where Level in~ ("Error", "Warning")
| summarize Antall = count(), Sist = max(TimeGenerated) by App = tostring(split(_ResourceId, "/")[-1]), Level, Melding = substring(Message, 0, 200)
| top 20 by Sist desc
''', 'table', '50', workspaceScope, 'Ingen plattformfeil eller -advarsler i valgt tidsrom.', {})
  metricTile('plan', 'App Service-planen: CPU og minne (%)', 'microsoft.web/serverfarms', appServicePlan.id, ['CpuPercentage', 'MemoryPercentage'], '50')
  metricTile('mysql', 'MySQL: CPU og minne (%)', 'microsoft.dbformysql/flexibleservers', mysqlServer.id, ['cpu_percent', 'memory_percent'], '50')
  kqlTile('slow-queries', 'Trege MySQL-spørringer', '''
AzureDiagnostics
| where Category == "MySqlSlowLogs"
| project TimeGenerated, Sekunder = column_ifexists("query_time_d", real(null)), ['Rader lest'] = column_ifexists("rows_examined_d", real(null)), Database = column_ifexists("db_s", ""), Sql = substring(column_ifexists("sql_text_s", ""), 0, 300)
| top 50 by Sekunder desc
''', 'table', '100', workspaceScope, 'Ingen spørringer over ${slowQueryThresholdSeconds} sekunder i valgt tidsrom.', {})
  kqlTile('ingestion', 'Loggvolum per dag (MB)', '''
Usage
| where IsBillable == true
| summarize MB = round(sum(Quantity), 1) by bin(TimeGenerated, 1d), DataType
''', 'barchart', '100', workspaceScope, 'Ingen fakturerbare logger i valgt tidsrom.', {})
]

resource workbook 'Microsoft.Insights/workbooks@2023-06-01' = {
  name: workbookId
  location: location
  tags: tags
  kind: 'shared'

  properties: {
    displayName: 'Invi prod'
    category: 'workbook'
    sourceId: toLower(logAnalytics.id)
    version: 'Notebook/1.0'
    serializedData: string({
      version: 'Notebook/1.0'
      items: workbookItems
      fallbackResourceIds: [
        toLower(logAnalytics.id)
      ]
      '$schema': 'https://github.com/Microsoft/Application-Insights-Workbooks/blob/master/schema/workbook.json'
    })
  }
}

output appInsightsId string = appInsights.id
output appInsightsName string = appInsights.name
output actionGroupId string = actionGroup.id
output workbookId string = workbook.id
