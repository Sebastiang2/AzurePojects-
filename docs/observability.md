# Overvåking, logging og sporing

Alt samles på ett sted: Log Analytics-workspacet `log-invi-prod-001`. Dit skriver alle appene, databasen og Key Vault. Én
Application Insights-ressurs (`appi-invi-prod-001`), ett dashboard og én mottakerliste for varsler ligger over det. Alt er
deklarert i [`Infrastructure/modules/observability.bicep`](../Infrastructure/modules/observability.bicep) og rulles ut med
nøkkelen `observability` bak sikkerhetsgaten.

## Hvor du ser

| Hva | Hvor |
|---|---|
| Oversikt over alt | Azure-portalen → Monitor → Workbooks → **Invi prod** (ligger i `rg-invi-prod-swc-001`) |
| Søk i logger | `log-invi-prod-001` → Logs |
| Alarmer som har gått | Monitor → Alerts |
| Kartet over appene og kallene mellom dem | `appi-invi-prod-001` → Application map (etter fase 2) |

Dashboardet viser: appene med forespørsler, 5xx, 4xx, unntak og p95-svartid; oppetid fra utsiden; 5xx og unntak over tid;
de hyppigste unntakene; kall som feilet; plattformfeil (oppstart, container); CPU og minne for App Service-planen og MySQL;
trege MySQL-spørringer; loggvolum per dag. `GET /` (Always On-ping) og helsesjekker er holdt utenfor forespørselstallene.
Alt gjelder valgt **Tidsrom** øverst (standard 24 timer). En tom rute sier «Ingen … i valgt tidsrom»: da har det ikke skjedd
noe der, den er ikke ødelagt. Velg 7 eller 30 dager for å se lenger tilbake.

Tabellene i workspacet:

| Tabell | Innhold |
|---|---|
| `AppRequests`, `AppDependencies`, `AppExceptions`, `AppTraces` | telemetri fra appene; `AppRoleName` er app-navnet |
| `AppAvailabilityResults` | oppetidstestene |
| `AppServiceHTTPLogs`, `AppServiceConsoleLogs`, `AppServicePlatformLogs`, `AppServiceAuditLogs` | App Service (front end, stdout, oppstart, Kudu-pålogginger) |
| `AZKVAuditLogs` | hvem som leste hvilken hemmelighet i `kv-invi-prod-001`, og hvert avslag |
| `AzureDiagnostics` med `Category == "MySqlSlowLogs"` | MySQL-spørringer tregere enn 2 sekunder |

## Hvem får varsler

Action group `ag-invi-prod-001` sender e-post til brukerne som har rollen **Owner direkte på abonnementet** (i dag én bruker).
Ingen e-postadresse står i Git. En gruppe som har rollen, får ikke e-posten. Skal flere varsles, legg adressen i
`additionalAlertEmails` i [`prod.observability.bicepparam`](../Infrastructure/environments/prod.observability.bicepparam).

## Alarmene

| Alarm | Går når | Alvor |
|---|---|---|
| `alert-invi-availability-*` | en oppetidstest feiler fra minst 2 av 3 steder innen 15 minutter | 1 |
| `alert-invi-healthcheck-studio-api` | App Service Health check sier at Studio API er usunn | 1 |
| `alert-invi-http5xx-<app>` (alle fem) | mer enn 5 svar med 5xx på 15 minutter | 2 |
| `alert-invi-exceptions` | mer enn 20 unntak fra én app på 15 minutter (normalt er det noen få i uken) | 2 |
| `alert-invi-plan-cpu`, `-plan-memory` | planen over 80 % CPU eller 85 % minne i snitt i 15 minutter (minnet ligger rundt 66 %) | 2 |
| `alert-invi-mysql-cpu`, `-storage`, `-connections`, `-cpu-credits` | CPU over 80 %, lagring over 80 %, over 250 av 341 tilkoblinger, eller CPU-kredittene (Burstable) under 100 | 2 |
| `alert-invi-log-cap` | dagsgrensen på 1 GB i workspacet er nådd, og logger kastes resten av dagen | 3 |

4xx varsles det ikke på: Always On-ping og skannere gjør at rundt 60 % av Data API-ens forespørsler er 404 på `GET /`.

Oppetidstestene (standardtester, hvert 15. minutt fra West Europe, North Europe og UK South) sjekker også at TLS-sertifikatet
har minst 7 dager igjen:

* `https://api.cetchapp.com/v1/extras/ready` (Data API, leser databasen)
* `https://studio.invi.lol/api/health?deep=1` (Studio web, kaller også Studio API)
* `https://invi.lol/` (landingssiden)

Auth API og Studio API kan ikke nås utenfra; de dekkes av 5xx-alarmene, helsesjekken og Studio-testen.

## Kostnad

| Hva | Omtrent per måned |
|---|---|
| Oppetidstester: 3 tester × 3 steder hvert 15. minutt, om lag 26 000 kjøringer à 0,000645 USD (Sweden Central, lest 2026-12-10) | 17 USD |
| Alarmregler (15 metrikk-alarmer og 2 logg-alarmer) | 2–3 USD |
| Logger | 0: om lag 2,6 GB i måneden, under de 5 GB som er gratis per faktureringskonto |

Hvert 5. minutt i stedet for hvert 15. gir raskere varsel til tre ganger prisen for testene (`availabilityFrequencySeconds`).

## Utrulling

```bash
bash Infrastructure/scripts/deploy.sh --deployment observability --dry-run
bash Infrastructure/scripts/deploy.sh --deployment observability
```

Utrullingen skriver ingen app settings og ingen site-konfigurasjon, så ingen app starter på nytt. Den lager 26 ressurser,
legger til tre diagnostikkinnstillinger og setter to MySQL-parametere (`slow_query_log` til `ON`, `long_query_time` til 2).
Begge parameterne tar effekt uten omstart. Contributor er nok.

Etterpå:

1. **Test varslingen.** Monitor → Alerts → Action groups → `ag-invi-prod-001` → *Test action group*. Bekreft at e-posten kom
   frem til eieren av abonnementet. Kommer den ikke, legg til en adresse i `additionalAlertEmails`.
2. **Les oppetidstestene etter en time.** `AppAvailabilityResults` skal vise vellykkede kjøringer fra alle tre stedene.
   Feiler `api.cetchapp.com` eller `studio.invi.lol` mens appene svarer, blokkerer trolig en Cloudflare-regel Azure-agentene
   (et falskt varsel, ikke et brudd).
3. **Smart Detection.** Azure lager selv regelen «Failure Anomalies - appi-invi-prod-001» og kobler den til den håndlagde
   action groupen «Application Insights Smart Detection». Den sender til rollene Monitoring Contributor og Monitoring Reader,
   som ingen har. Alarmene over erstatter den.

**Rollback.** En Incremental-utrulling sletter ingenting, så alarmer og tester fjernes ved å slette ressursene (eller slå
dem av i portalen). MySQL-parameterne rulles tilbake med `slowQueryLogEnabled = false` og `slowQueryThresholdSeconds = 10`
(serverens standard), med de omvendte overgangene i manifestets `allowedChanges`.

## Neste faser

**Fase 2: alle appene til `appi-invi-prod-001`.** Koblingsstrengen byttes i `main` (Data API og Auth API), `adminapp-a`,
`studioapi-a` og `studio-web-a`. Hver app starter på nytt én gang (R-RESTART). Alarmene leser workspacet per `AppRoleName`,
ikke en bestemt App Insights-ressurs, så de virker før, under og etter byttet. De fem gamle ressursene kan slettes når
historikken deres (90 dager) ikke trengs lenger; dataene ligger i samme workspace.

**Fase 3: sporing i koden (app-repoene, ikke her).** I dag henger bare kall fra Data API til Auth API sammen i én trace.
* Next.js-appene (Studio web, admin) bruker Node-agenten 2.9.6, som ikke fanger `fetch`. Kall fra Studio web til Studio API og
  fra admin til Data API vises derfor ikke. Azure Monitor OpenTelemetry (`@azure/monitor-opentelemetry`) i appen løser det.
* Ingen app viser databasekall (`MySql.Data` fanges ikke av agenten). Azure Monitor OpenTelemetry for ASP.NET Core med
  MySQL-instrumentering gir dem.
* Data API logger hver SQL-kommando fra EF Core på Information-nivå (89 000 linjer i uken, om lag to tredeler av all logg), og
  lagrer dem to ganger: i `AppTraces` og i `AppServiceAppLogs` (diagnostikkinnstillingen `inviMetrics` i `main`). Å senke
  `Microsoft.EntityFrameworkCore.Database.Command` til Warning og fjerne `AppServiceAppLogs` kutter det meste av volumet.

## Funn ved kartleggingen (2026-12-10)

* **Ingen fikk varsler.** Den eneste action groupen sendte til roller ingen har.
* **35 000 `MySqlException` 10.–14. november 2026** fra en bakgrunnstjeneste i Data API (opptil 9 900 per dag), uten varsel.
  `alert-invi-exceptions` ville gått etter 15 minutter.
* **Push til iOS Live Activities feiler.** `AppleLiveActivityService.CreateApnsJwt` i Data API kaster `ArgumentException` («No
  supported key formats were found … PEM-encoded key») 19 ganger siden 11. november: APNs-nøkkelen som appen får, kan ikke
  leses som PEM. Må undersøkes i Data API.
* **Auth API hadde ingen diagnostikkinnstilling,** og MySQL og Key Vault sendte ingen logger.
* **Sikkerhetsgaten:** tre kall i `collect-live.sh` manglet `--subscription`, så gaten stoppet på manglende bevis når Azure
  CLI-ens standardabonnement lå i en annen tenant. Rettet, med test i `hardening.test.mjs`.
