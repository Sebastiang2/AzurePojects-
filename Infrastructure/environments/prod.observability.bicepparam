using '../modules/observability.bicep'

// Monitoring of production in one place (docs/observability.md). Through the safety gate only:
//   bash Infrastructure/scripts/deploy.sh --deployment observability --dry-run
//   bash Infrastructure/scripts/deploy.sh --deployment observability
// It writes no App Settings and restarts no app. It creates the shared Application Insights resource, the action group, the
// alerts, the availability tests and the workbook, adds the missing diagnostic settings (Auth API, Key Vault, MySQL) and turns
// on the MySQL slow query log. No secret, no e-mail address: alerts go to the subscription's Owner role.

param workloadName = 'invi'
param environment = 'prod'
param instance = '001'
param location = 'swedencentral'

param tags = {
  environment: 'prod'
  application: 'invi'
  managedBy: 'bicep'
}

// healthCheck mirrors App Service Health check on the site: only the Studio API has it on (prod.studioapi.bicepparam,
// studioHealthCheckEnabled). The Data API's is off (prod.bicepparam, dataApiHealthCheckEnabled); set it here when that changes.
param sites = [
  { key: 'data-api', healthCheck: false }
  { key: 'auth-api', healthCheck: false }
  { key: 'admin', healthCheck: false }
  { key: 'studio', healthCheck: false }
  { key: 'studio-api', healthCheck: true }
]

// Public addresses only: the Studio API and the Auth API cannot be reached from outside. Studio's deep check also calls the
// Studio API, so it covers both. /v1/extras/ready reads the database, so it also fails when MySQL is unreachable.
param availabilityTests = [
  { key: 'data-api', displayName: 'Data API: api.cetchapp.com/v1/extras/ready', url: 'https://api.cetchapp.com/v1/extras/ready' }
  { key: 'studio', displayName: 'Studio: studio.invi.lol/api/health?deep=1', url: 'https://studio.invi.lol/api/health?deep=1' }
  { key: 'landing', displayName: 'Landing page: invi.lol', url: 'https://invi.lol/' }
]

// Every run is billed (0.000645 USD per run in Sweden Central, read 2026-12-10). 3 tests x 3 locations every 15 minutes is
// about 26,000 runs, about 17 USD a month. 300 or 600 seconds detects faster at three or 1.5 times the cost.
param availabilityFrequencySeconds = 900

// West Europe, North Europe, UK South. An alert needs two of them to fail, so one flaky location does not page anybody.
param availabilityLocations = [
  'emea-nl-ams-azr'
  'emea-gb-db3-azr'
  'emea-ru-msa-edge'
]
param availabilityFailedLocations = 2

param http5xxThreshold = 5
param exceptionThreshold = 20

// Rollback: false and 10 (the server defaults), with the reverse transitions in the manifest.
param slowQueryLogEnabled = true
param slowQueryThresholdSeconds = 2

// The Owner role of the subscription is the recipient. Add an address here only if the Owner's e-mail is not the one that
// should be woken up.
param additionalAlertEmails = []
