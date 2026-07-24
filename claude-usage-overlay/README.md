# Claude Usage Overlay

Mini-overlay rechtsonder op je scherm (always-on-top) met je actuele Claude-limieten:
de 5-uurs sessielimiet en de weeklimieten, precies zoals `/usage` in Claude Code ze toont.
Onderin zie je ook de live servicestatus van [status.claude.com](https://status.claude.com)
(groen = operationeel, geel/oranje/rood = storing, blauw = onderhoud).
Ververst elke 60 seconden.

## Starten

Dubbelklik op **`Start Claude Usage Overlay.vbs`** — de overlay verschijnt rechtsonder,
zonder consolevenster.

## Eenmalige setup (login)

De overlay heeft een eigen login nodig (de Claude desktop-app bewaart zijn login
versleuteld en onbruikbaar voor andere apps). De login zit in de overlay ingebouwd:

1. Start de overlay — je ziet het login-schermpje
2. Klik **1. Open login-pagina** en log in via de browser met je Claude-account
3. Kopieer de code die de browser toont, plak hem in het invoerveld en
   klik **3. Bevestigen**

De token wordt opgeslagen in `%USERPROFILE%\.claude\.credentials.json` en daarna
automatisch ververst; je hoeft dit maar één keer te doen.

## Bediening

| Actie | Resultaat |
|---|---|
| Slepen | Overlay verplaatsen (positie wordt onthouden) |
| Tandwiel | Instellingenvenster openen |
| Sync-knop (draaipijl) | Direct verversen |
| Pijltje naast het kruisje | Compacte weergave aan/uit (alles in 1 rij; wordt onthouden) |
| Muis eroverheen | Achtergrond wordt dekkend; in rust is hij glazig doorzichtig |
| Rechtermuisklik | Menu: nu verversen, ververs-interval, instellingen, terug naar rechtsonder, statuspagina openen, afsluiten |
| Muis op statusregel | Popup met status per component en actuele incidenten |
| Klik op statusregel | Opent status.claude.com in de browser |

## Instellingen

Via het tandwiel (of rechtermuisklik > Instellingen...):

- Ververs-interval (1m / 5m / 10m / 30m)
- Positie automatisch resetten (uit / 15m / 30m / 1u / 2u / 4u): zet het paneel
  periodiek terug naar rechtsonder, voor als het toch wegraakt
- Dekking van de achtergrond in rust en bij hover (%)
- Compacte weergave aan/uit
- Extra usage (credits)-balk tonen of verbergen
- Credits wel/niet laten meetellen in het statusbolletje
- **Config (JSON)**: kopieer de volledige huidige configuratie met één knop, of plak
  een (bijv. door een AI gegenereerde) config en klik *Importeren* om alles in één
  keer over te nemen. Zelfde formaat als `%LOCALAPPDATA%\ClaudeUsageOverlay\settings.json`.
| Kruisje rechtsboven | Afsluiten |

## Automatisch starten met Windows

- **`Autostart inschakelen.cmd`** — zet een snelkoppeling in je opstartmap
- **`Autostart uitschakelen.cmd`** — haalt hem weer weg

## Forecast ("Tesla-modus")

De overlay logt elke meting naar `%LOCALAPPDATA%\ClaudeUsageOverlay\history.csv`
(7 dagen bewaard) en berekent daaruit je verbruikstempo. Dreigt een limiet vol te
raken vóór de reset, dan verschijnt een waarschuwing met advies, bijvoorbeeld:

> ⚠ Bij dit tempo vol over ~3u - doe ~40% rustiger

- **Sessielimiet (5 uur)**: recent tempo, venster 1,5 uur, forecast na ±20 minuten.
  Bij zo'n kort venster is een burst representatief.
- **Weeklimieten**: standaard het **gemiddelde sinds de reset**, inclusief nachten
  en pauzes, vanaf ±17 uur na de reset. Een burst van een paar uur lineair
  doortrekken over dagen gaf anders vals alarm ("vol over 2 dagen" bij 11% verbruik).
- In compacte weergave zie je een ⚠ bij het label; de details staan in de tooltip
- Geen waarschuwing = je haalt de reset met het huidige tempo

Via het instellingenvenster kun je de **forecast-basis** voor weeklimieten omzetten
naar *Recent tempo* als je liever eerder gewaarschuwd wordt (gevoeliger, meer ruis).

## Kleuren

- Groen: onder 70% verbruikt
- Oranje: 70-90%
- Rood: 90% of meer (het bolletje in de titel volgt de hoogste balk)

## Over het ververs-interval en 429-fouten

Het usage-endpoint is bedoeld voor incidenteel gebruik (de `/usage`-opdracht, de
Usage-pagina in de app), niet voor continu pollen. De limiet geldt **per account**,
dus je desktop-app, browser-tabs en Claude Code-sessies tellen mee. Vraag je te
vaak, dan krijg je `429 Too Many Requests` — onschuldig, maar dan staan de cijfers stil.

Daarom: standaard **elke 5 minuten** (usage verandert toch langzaam), automatische
backoff tot 10 minuten na een 429, en de laatst opgehaalde cijfers worden gecachet
zodat de overlay na een herstart meteen data toont in plaats van een leeg paneel.
Loop je toch tegen 429's aan, zet het interval dan hoger via het instellingenvenster.

## Problemen oplossen

- **"Nog niet ingelogd"** — doorloop de eenmalige setup hierboven.
- **"Token verlopen of ongeldig (401)"** — sluit de overlay af, start opnieuw en
  log opnieuw in via het login-schermpje.
- **Overlay buiten beeld** (bijv. na loskoppelen tweede monitor) — rechtermuisklik >
  *Terug naar rechtsonder*, of verwijder `%LOCALAPPDATA%\ClaudeUsageOverlay\settings.json`.
- Handmatig starten met zichtbare fouten: open PowerShell in deze map en draai
  `powershell -NoProfile -ExecutionPolicy Bypass -File .\ClaudeUsageOverlay.ps1`

## Technisch

- Eén PowerShell-script met WPF; geen installatie of dependencies.
- Data: `GET https://api.anthropic.com/api/oauth/usage` (het officiële endpoint dat
  Claude Code zelf voor `/usage` gebruikt), met automatische token-refresh via
  `https://console.anthropic.com/v1/oauth/token`.
- Netwerkverkeer draait in een achtergrond-runspace zodat de UI vloeiend blijft.
- Instellingen (positie): `%LOCALAPPDATA%\ClaudeUsageOverlay\settings.json`
