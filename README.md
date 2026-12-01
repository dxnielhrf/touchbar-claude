# Claude Buddy – Bühne

Die Touchbar eines MacBook Pro als Leitstand für **alle** Claude-Code-Sessions, auch die von einem zweiten Mac.
Jede Session ist ein kleiner Claude: Du siehst, wer arbeitet, wer eine Freigabe braucht und wer eine Frage hat.
Harmlose Freigaben erteilst du mit einem Tipp, ohne das Programm zu wechseln, in dem du gerade arbeitest.

![Mehrere Sessions auf der Touchbar](docs/images/overview.gif)

> Fork von [Claude Buddy](https://github.com/SyedAliAsghar-512/touchbar-claude) (früher Touchbar Claude+: Befehlsleiste, Statistik,
> Animationen je Tätigkeit, Sessions-Seite, Island für Macs ohne Touchbar), das selbst auf
> [Touchbar Claude](https://github.com/nokzon/touchbar-claude) von Janelle Tan aufbaut (Maskottchen, Session-Erkennung).
> Alle MIT. Dieser Fork ergänzt die Bühne für viele Sessions, Freigaben per Tipp, Rückfragen, Subagenten, Sub-Chats, einen zweiten Mac
> über Tailscale, Diktat und den Usage-Ring. Die App heißt wie im Original „Claude Buddy“.

---

## Inhalt

- [Was es kann](#was-es-kann)
- [Wie alles zusammenhängt](#wie-alles-zusammenhängt)
- [Warum zwei Macs?](#warum-zwei-macs)
- [Installation: nur ein MacBook](#installation-nur-ein-macbook)
- [Installation: MacBook + zweiter Mac](#installation-macbook--zweiter-mac)
- [Sicherheit](#sicherheit)
- [Testen und Screenshots](#testen-und-screenshots)
- [Grenzen](#grenzen)
- [Deinstallieren](#deinstallieren)

---

## Was es kann

### Die Bühne

Wer dich gerade braucht, steht groß links. Alle anderen warten klein in einer Reihe dahinter.

- **Farbe des Claudes = Mac:** orange ist dieses MacBook, blau der zweite Mac, grau ein Mac, den Tailscale als offline meldet.
- **Hut = Chat:** Jede Session trägt einen eigenen Hut (grün, gelb, pink, lila, türkis, weiß), stabil über Neustarts.
  So erkennst du Chats wieder, ohne den Namen zu lesen.
- **Name = Chat-Titel** aus der Seitenleiste der Claude-App, nicht der Ordner (`scratch-2026-…`).
- **Antippen:** Ein kleiner Claude kommt nach vorne und zeigt Projekt, Tätigkeit, Laufzeit und Kontext. Ein zweiter Tipp öffnet genau diesen Chat
  in der Claude-App (`claude://code/continue`, aus dem Original).
- **Er spielt, was Claude tut** (aus dem Original): liest bei „Read“, schreibt an einer Tafel bei „Edit“, tippt am Laptop bei Befehlen,
  dreht einen Globus im Web, hat eine Lupe beim Suchen, macht nach 10 Minuten Kaffeepause und trägt nachts eine Schlafmütze.
- **Unter jedem Claude** ein dünner Kontext-Balken (orange ab 80 %). Nach 20 Minuten an einer Anfrage erscheint ein Uhr-Symbol.
- **Fertig:** Die Fahne weht 45 Sekunden, danach steht der Claude still da. Nach 5 Minuten Ruhe verschwindet er von der Leiste.

| | |
|---|---|
| ![Fertig](docs/images/done.gif) | Fertig: Fahne, dann Stillstand („fertig vor 5s“) |
| ![Viele Sessions](docs/images/many.png) | Viele Sessions: Was nicht passt, steckt in **+N**. Antippen blättert weiter |

### Freigaben auf der Touchbar

Braucht eine Session eine Erlaubnis, hüpft über ihr ein **rotes „!“** und eine **rote Blase** erscheint. Antippen zeigt, worum es genau geht.

![Freigabe](docs/images/permission.gif)

![Freigabe geöffnet](docs/images/approval.png)

- **Ja** gibt es nur, wenn der ganze Befehl auf die Leiste passt und nichts Riskantes enthält.
- **Riskant** heißt zum Beispiel `rm`, `mv`, `sudo`, `git push`/`reset`, `ssh`, `sh -c`, Cloud-CLIs, `deploy`, verkettete Befehle (`;`, `&&`, `$(…)`) oder mehrzeilige Befehle.
  Dann gibt es nur **Nein** und **In App**, und der Befehl steht rot da.
- Dateien im Projekt werden relativ angezeigt (`notiz.md` statt `/Users/…/notiz.md`).
- Nach einer Antwort springt die Ansicht direkt zur nächsten offenen Freigabe, auch aus anderen Sessions.
- Der Dialog in der Claude-App erscheint **gleichzeitig**. Wer zuerst antwortet, gewinnt. Antwortest du in der App, verschwindet die Blase auf der Touchbar
  in etwa 1 s, und ein späteres „Ja“ dort wirkt nicht mehr.

![Riskante Freigabe](docs/images/approval-risky.png)

### Rückfragen im Chat

Wartet Claude im Chat auf deine Antwort, bekommt die Session ein **blaues „?“** und eine **blaue Blase**. Das gilt für eine Rückfrage per Dialog, einen
Abschluss mit Frage oder eine Antwort, deren letzter Absatz eine Frage enthält. Nach 30 Sekunden tritt sie zurück in die Reihe, nur das „?“ hüpft weiter.
Antippen holt die Blase zurück, ein zweiter Tipp öffnet Claude.

| | |
|---|---|
| ![Rückfrage](docs/images/question.gif) | Neue Rückfrage |
| ![Rückfrage nach 30 s](docs/images/question-quiet.png) | Nach 30 s: nur noch das „?“ in der Reihe |

Rot ist also immer eine Freigabe und blau eine Frage. Das erkennst du, ohne zu lesen.

**Schnell antworten:** Ein Tipp auf die blaue Blase zeigt **Ja, weiter**, **Nein** und **In App**. „Ja, weiter“ und „Nein“ öffnen genau diesen Chat
und tippen die Antwort hinein. Sessions vom zweiten Mac lassen sich nicht direkt öffnen, dort gibt es nur „In App“.

### Benachrichtigung aufs Handy (n8n → Telegram)

Trägst du in `~/.claude/tbc/config` einen Webhook ein, meldet die App dorthin, wenn eine Session eine **Freigabe** braucht, eine **Rückfrage** hat oder nach
mindestens 2 Minuten Arbeit **fertig** ist:

```
# ~/.claude/tbc/config
TBC_WEBHOOK=https://n8n.example.org/webhook/<zufällige-id>
# ~/.claude/tbc/webhook-header   (chmod 600, gleiche Datei auf beiden Macs)
X-TBC-Secret: <openssl rand -hex 32>
```

Ohne Geheimwert wird nichts gesendet. In n8n prüft der Webhook-Knoten den Header per „Header Auth“-Credential und lehnt alles andere mit 403 ab.
Ist das MacBook nicht erreichbar, meldet der zweite Mac selbst (gleiche Datei, `TBC_WEBHOOK=… TBC_WEBHOOK_HEADER=… ./install-remote.sh …`).

Gesendet wird nur `{"kind": "permission|question|done", "project": "<Chat-Titel>", "host": "<Mac>", "minutes": 5}`, nie der Befehlstext.
Nur `https://`-Adressen werden angenommen. In n8n reicht ein Workflow aus Webhook-Knoten (Header-Prüfung) und Telegram-Knoten.

### Subagenten und Sub-Chats

- **Subagenten:** Startet eine Session Subagenten, laufen kleine hämmernde Claudes zu ihren Füßen mit.
- **Sub-Chats:** Startet eine Session eine andere Session, reiht sich die neue etwas kleiner hinter ihr ein, mit einer Linie verbunden.

![Subagenten](docs/images/subagents.gif)

![Sub-Chats und ein Mac offline](docs/images/subchats.png)

### Rechts auf der Leiste

![Diktat läuft](docs/images/dictation.png)

| Taste | Was sie tut |
|---|---|
| **+** | Öffnet eine neue Code-Session in der Claude-App (`claude://code/new`) |
| Claude | Die Bühne |
| Stapel | Sessions-Seite (aus dem Original): ein Knopf pro Session mit Kontext in Prozent, Tippen öffnet den Chat |
| **>_** | Alle Slash-Befehle, siehe unten |
| Ring | Füllt sich mit deinem 5-Stunden-Limit. Antippen zeigt die Details |
| Mikrofon | Startet und stoppt das Diktat in der Claude-App, auch wenn ein anderes Programm vorne ist. Blau, solange es läuft |

### Befehle

![Befehle](docs/images/page-commands.png)

- **Alle Befehle:** eingebaute (direkt aus der installierten Claude-Code-Version gelesen, also auch neue wie `/goal`), eigene, die des Projekts und die von Plugins.
- **Deine meistgenutzten zuerst.** Gezählt wird aus deinen Transkripten und aus Tipps auf der Leiste.
- **Live-Vorschläge:** Tippst du in Claude `/ad`, springt die Leiste zu den passenden Befehlen, auch mitten im Text. Ein Tipp ersetzt `/ad` durch den ganzen Befehl.

### Statistik

![Statistik](docs/images/page-stats.png)

Sitzungs- und Wochenlimit mit Reset-Zeit, Kontext der aktuellen Session sowie Tokens, Prompts und Sessions von heute.
Die Limits kommen aus [Claude Usage](https://github.com/hamed-elfayome/Claude-Usage-Tracker), siehe nächster Abschnitt.

### Wenn etwas nicht stimmt

- Ein **gelbes Dreieck** ganz rechts auf der Bühne meldet zum Beispiel: Tailscale aus, Port belegt, Token fehlt oder Bedienungshilfen fehlen. Antippen zeigt den Grund.
- Offene Freigaben stehen zusätzlich im **Menüleisten-Symbol** mit Ja, Nein und „In der Claude-App öffnen“. Das ist der Ersatzweg, falls ein macOS-Update die globale Touchbar bricht.
- Kurze **Töne**, wenn eine Session fertig ist („Glass“) oder dich braucht („Tink“). Abschaltbar im Menü.

---

## Wie alles zusammenhängt

```mermaid
flowchart LR
  subgraph mini["Zweiter Mac (optional)"]
    S2["Claude-Code-Sessions"] -->|Hooks| B2["tbc-bridge.sh"]
  end
  subgraph mb["MacBook mit Touchbar"]
    S1["Claude-Code-Sessions"] -->|Hooks| H1["claudebar-hook.sh"]
    S1 -->|"PermissionRequest, Subagenten"| B1["tbc-bridge.sh"]
    H1 -->|"~/.claude/claudebar/sessions"| APP
    B1 -->|"HTTP 127.0.0.1:47820"| APP["Claude Buddy.app"]
    T["Transkripte ~/.claude/projects"] --> APP
    CU["Claude Usage: widget/snapshot.json"] --> APP
    CA["Claude-App: Eingabefeld, Mikrofon (Bedienungshilfen)"] <--> APP
    TS["Tailscale status"] --> APP
    APP -->|"privates Touchbar-API"| TB(("Touchbar"))
  end
  B2 -->|"HTTP über Tailscale, Token"| APP
```

| Woher | Was | Wie |
|---|---|---|
| **Claude-Code-Hooks** | Status jeder Session (arbeitet, wartet, fertig, Rückfrage), Subagenten | `~/.claude/settings.json` ruft bei jedem Ereignis ein Shell-Skript auf |
| **`PermissionRequest`-Hook** | Freigaben | `tbc-bridge.sh permission` schickt die Anfrage an die App und wartet auf deinen Tipp. Ohne Antwort schweigt er, dann gilt Claudes eigener Dialog |
| **Transkripte** | Kontext, Chat-Titel, Eltern-Session eines Sub-Chats (`derived-from`), ob eine Rückfrage offen ist, ob der Dialog schon beantwortet wurde | `~/.claude/projects/*/*.jsonl`, nur lesend |
| **Claude Usage** | Sitzungs- und Wochenlimit | Die Menüleisten-App [Claude Usage](https://github.com/hamed-elfayome/Claude-Usage-Tracker) schreibt für ihr Widget `~/Library/Application Support/Claude Usage/widget/snapshot.json`. Wir lesen nur diese Datei, ohne Token und ohne Netzwerk. Ohne Claude Usage kommen die Werte aus Terminal-Statuszeilen oder aus der Anzeige im Eingabefeld der Claude-App |
| **Claude-App (Bedienungshilfen)** | Diktat und Live-Befehlsvorschläge | Drückt Claudes eigenes Mikrofon (ein Kontrollkästchen „Zum Aufnehmen gedrückt halten“ / „Diktat stoppen“) und liest das Wort, das du gerade tippst |
| **Claude-Code-Programm** | Liste der eingebauten Befehle | einmal pro Version aus der Datei unter `~/.local/share/claude/versions/` gelesen und zwischengespeichert |
| **Tailscale** | Ist der zweite Mac online? | `Tailscale status --json` jede Minute |

**Warum Hooks und kein API?** Claude Code meldet seinen Zustand nur über Hooks. Der Freigabe-Hook läuft, während der Dialog schon offen ist.
Die Tests haben gezeigt: Antwortet der Hook, schließt sich der Dialog. Klickst du im Dialog, beendet Claude den Hook. So entsteht das „wer zuerst antwortet, gewinnt“.

**Warum ein privates Touchbar-API?** Normale Apps zeigen Touchbar-Inhalte nur, solange sie vorne sind. Damit die Leiste immer da ist, nutzt die App
wie Pock oder MTMR die Aufrufe aus `DFRFoundation`. Das ist nicht offiziell und kann ein macOS-Update brechen, deshalb gibt es den Ersatzweg über die Menüleiste.

---

## Warum zwei Macs?

Bei mir laufen lange Projekte auf einem **Mac mini**, der nie schläft. Am **MacBook** steuere ich sie per Remote Control der Claude-App und arbeite
nebenher an eigenen Sessions. Die Touchbar sitzt aber am MacBook. Darum schickt der Mac mini seine Hook-Ereignisse über **Tailscale** an die App auf
dem MacBook, und die Antwort auf eine Freigabe geht denselben Weg zurück.

- Die App auf dem MacBook nimmt Verbindungen an, aber nur auf `127.0.0.1` und der Tailscale-Adresse, nur mit Token und von außen nur von freigegebenen Tailscale-IPs.
- Ist das MacBook zugeklappt oder weg, gibt der Hook nach etwa 1 s auf. Auf dem Mac mini erscheint dann ganz normal der Dialog.

---

## Installation: nur ein MacBook

Für ein MacBook Pro mit Touchbar, ohne zweiten Mac. Tailscale brauchst du dafür nicht.

```bash
git clone https://github.com/dxnielhrf/touchbar-claude ~/Projekte/touchbar-claude
cd ~/Projekte/touchbar-claude
./install.sh --login
```

Das Skript
1. baut die App (Xcode oder Command Line Tools nötig) und legt sie nach `/Applications`,
2. sichert `~/.claude/settings.json` einmalig als `settings.json.claudebar-backup` und trägt die Hooks ein (bestehende Hooks bleiben),
3. legt `~/.claude/tbc/` an (Token und Konfiguration, nie im Repo),
4. startet die App bei jeder Anmeldung und nach einem Absturz neu.

Danach:
- **Bedienungshilfen** erlauben (Systemeinstellungen → Datenschutz & Sicherheit → Bedienungshilfen → „Claude Buddy“), für Diktat und Befehle.
- Optional **[Claude Usage](https://github.com/hamed-elfayome/Claude-Usage-Tracker)** installieren, für Sitzungs- und Wochenlimit im Ring.
- **Neue** Claude-Sessions öffnen. Laufende Sessions laden die Hooks erst beim nächsten Start.

**Damit die Bedienungshilfen-Freigabe Updates überlebt:** Ohne Apple-Zertifikat signiert macOS die App bei jedem Bau neu, und die Freigabe geht verloren.
`build.sh` nimmt deshalb ein eigenes Zertifikat „Touchbar Claude Local“ aus dem Anmelde-Schlüsselbund, wenn eines da ist.
Einmalig anlegen: `./make-signing-cert.sh`. `build.sh` kopiert die App außerdem nach `/Applications/Claude Buddy.app`.

Kein zweiter Mac? Dann brauchst du `install-remote.sh` und `--peer` nicht. Alles läuft über `127.0.0.1`.

---

## Installation: MacBook + zweiter Mac

Beide Macs im selben **Tailscale**-Netz.

**Auf dem MacBook:**
```bash
./install.sh --login --peer <Tailscale-IP des zweiten Macs>
```

**Token zum zweiten Mac** (der Token ist eine Datei, er erscheint nie in Befehlszeilen):
```bash
cat ~/.claude/tbc/header | /Applications/Tailscale.app/Contents/MacOS/Tailscale file cp --name header - <Name des zweiten Macs>:
```

**Auf dem zweiten Mac** (braucht nur `jq` und `curl`, kein Xcode):
```bash
git clone https://github.com/dxnielhrf/touchbar-claude ~/Projekte/touchbar-claude
cd ~/Projekte/touchbar-claude
./install-remote.sh http://<Tailscale-IP des MacBooks>:47820 ~/Downloads/header && rm ~/Downloads/header
```
Erwartet ist die Zeile `MacBook reached: OK`. Fragt die macOS-Firewall auf dem MacBook nach eingehenden Verbindungen für „Claude Buddy“, klickst du auf **Erlauben**.

---

## Sicherheit

- **Die Touchbar kann nie mehr erlauben als der Hook.** Ob ein Befehl riskant ist, entscheidet `tbc-bridge.sh` auf dem Mac, auf dem die Session läuft,
  und prüft es nach dem Tipp noch einmal. Ein „Ja“ für einen riskanten Befehl wird verworfen.
- **Immer nur einmal erlauben.** Die Touchbar setzt nie „immer erlauben“ und ändert nie den Berechtigungsmodus.
- **Netzwerk:** nur `127.0.0.1` und die Tailscale-Adresse, Bearer-Token, IP-Freigabeliste. Kein Port im Router.
- **Daten:** Der volle Befehlstext geht über Tailscale (verschlüsselt) zum MacBook. Enthält ein Befehl Geheimnisse im Klartext, stehen sie kurz auf der Touchbar.
- **Screenshot-Modus** (`defaults write com.touchbarclaude.app demo -bool YES`) zeigt nur erfundene Sessions und keinen Kontonamen.

---

## Testen und Screenshots

```bash
sh hooks/test-tbc-bridge.sh      # Risiko-Regeln und Rückfrage-Erkennung (36 Fälle)
sh docs/demo.sh                  # rendert alle Bilder in docs/images aus erfundenen Sessions (braucht ffmpeg)
```

Getestet auf einem MacBook Pro 13" M2 (Mac14,7) mit macOS 27 und einem Mac mini als zweitem Mac:
Ja und Nein auf der Touchbar, Erlauben und Ablehnen im Dialog, riskante Befehle, zwei Sessions gleichzeitig, Sub-Chats, Rückfragen,
App beendet (der Dialog kommt sofort), Diktat beim App-Wechsel.

---

## Grenzen

- **Ohne Touchbar** zeigt das Original die Seiten in einer „Island“ oben am Bildschirm (Menü: „Show at top of screen instead“). Die Bühne,
  Freigaben per Tipp und der zweite Mac sind für die Touchbar gebaut und auf der Island nicht getestet.
- Das private Touchbar-API kann mit einem macOS-Update brechen. Dann bleiben Menüleiste und Island.
- **Sessions vom zweiten Mac** öffnen beim Antippen nur die Claude-App, nicht den einzelnen Chat. Den Remote-Control-Chat kennt die App auf dem MacBook nicht unter seiner ID.
- **Fable- oder modellspezifische Wochenlimits** fehlen, weil Claude Usage sie nicht in seine Widget-Datei schreibt.
- **Diktat** setzt die deutsche oder englische Beschriftung von Claudes Mikrofon voraus. Andere Sprachen nutzen ⌘D als Ersatz.
- Die Erkennung von Sub-Chats und Rückfragen liest das Transkript-Format von Claude Code, das sich ändern kann.

---

## Deinstallieren

```bash
./install.sh --uninstall           # MacBook
./install-remote.sh --uninstall    # zweiter Mac
```
Danach bleiben nur das Zertifikat „Touchbar Claude Local“ im Schlüsselbund und der Eintrag in den Bedienungshilfen. Beides entfernst du von Hand.

---

## Lizenz

MIT. Maskottchen, Animationen und Session-Erkennung: [Janelle Tan](https://github.com/nokzon/touchbar-claude).
Befehlsleiste, Statistik, Animationen je Tätigkeit, Sessions-Seite, Island und App-Icon: [@SyedAliAsghar-512](https://github.com/SyedAliAsghar-512/touchbar-claude) und Mitwirkende.
Bühne, Freigaben, zweiter Mac und Diktat: dieser Fork.
Usage-Daten über die Widget-Datei von [Claude Usage](https://github.com/hamed-elfayome/Claude-Usage-Tracker) (eigenständige App, nicht enthalten).
