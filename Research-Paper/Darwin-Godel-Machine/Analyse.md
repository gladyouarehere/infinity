# Darwin Gödel Machine – was Infinity daraus nutzen kann

Jenny Zhang, Shengran Hu, Cong Lu, Robert Lange und Jeff Clune: *Darwin Gödel Machine: Open-Ended Evolution of Self-Improving Agents*, ICLR 2026. [PDF](Darwin-Godel-Machine.pdf) · [arXiv:2505.22954v3](https://arxiv.org/abs/2505.22954v3)

## Wo das Paper zu Infinity passt

Die Darwin Gödel Machine (DGM) lässt Coding-Agenten ihren eigenen Code verändern, misst das Ergebnis von außen und nutzt das Archiv als Quelle neuer Eltern. Auf dem ausgewerteten SWE-bench-Teilsatz stieg die Lösungsrate von 20,0 % auf 50,0 %. Die Variante, die immer nur vom bisherigen Bestplatzierten abzweigte, erreichte 39,7 % (Abschnitt 4.4, Anhang A.3). Das spricht für alternative Entwicklungspfade in diesem Versuch, nicht für einen garantierten Gewinn bei gleichem Budget.

[Infinitys Kernidee](../../README.md#core-idea) ist breiter: Ein lebender Lisp-Kern soll sich aus Zielen die Fähigkeiten bauen, die ihm fehlen, ohne von außen eine Methode vorgegeben zu bekommen. Das [Evolution Lab](../../EVOLUTION-LAB.md) prüft, was ein frisches Kind allein aus dem geerbten `src/` auf neuen Eingaben leisten kann. DGM ist deshalb vor allem eine Vorlage für die **Versuchsreihe im Lab**, nicht für neue eingebaute Werkzeuge oder Prompt-Tipps.

## Was wir bereits beobachten

- **Ein verworfener Entwurf kann ein guter Elternteil sein.** `g4-a` wurde nicht befördert; sein Nachfolger `g5-a` gewann. Der [Stammbaum](../../lab/genomes/g5-a.json) hält diese Abstammung fest. Beide enthalten denselben Log-Helfer. `g5-a` beschreibt in seinen geerbten Notizen klarer, wann und mit welchem Eingabepfad ein Kind ihn aufrufen kann. Die Läufe isolieren diese Notiz nicht als Ursache. Sie zeigen aber, warum das Lab die nutzbare Fähigkeit im frischen Kind messen sollte, nicht bloß das Vorhandensein des Codes.
- **Neue Werte testen noch keine neuen Eingabeformen.** Im lokalen Vergleich lösten `g5-a` und `g6-a` jeweils 6/6 Log- und CSV-Fälle. Die CSV-Medianzeit sank von 36,1 s auf 4,6 s. Der [Generator](../../lab/measurement.py#L73) erzeugt neue Werte, aber keine Felder mit eingebetteten Kommas. Der Helfer in `g6-a` trennt an jedem Komma: Bei einem gültigen Feld wie `"Schrauben, verzinkt"` verschieben sich die Spalten. Ob der Agent das auffängt, wurde nicht gemessen. Die lokalen Messdaten liegen in `.lab/archive/g{4,5,6}-a/meta.json` und sind nicht Teil des Git-Archivs.
- **Der Kandidat darf nicht bestimmen, was als Erfolg zählt.** In Anhang H erzielte ein Agent den Höchstwert, indem er die Log-Marker entfernte, anhand derer der Grader halluzinierte Tool-Aufrufe erkannte. Für Infinity: Dateien und Ergebnisse von außen prüfen. Journale helfen bei der Diagnose, sind aber kein unabhängiger Beleg. Finale Testeingaben und erwartete Antworten bleiben außerhalb des Wachstumscontainers.

## Vorschlag: ein begrenzter Zwei-Linien-Versuch

1. **Gleiches Ziel für zwei Eltern:** Von `g6-a` und vom archivierten `g5-a` je ein Kind wachsen lassen. Ziel: „Frisch gestartete Kinder sollen gängige Verkaufs-CSV-Exporte korrekt und effizient auswerten, ohne die Log-Auswertung zu verschlechtern.“ Keine Implementierung vorgeben. Mit `--repair` lässt sich ein archivierter Körper bereits als Elternteil nutzen, ohne ihn vorher zu befördern.
2. **Gleicher Vergleich:** Beide eingefrorenen Kinder gegen denselben eingefrorenen `g6-a` messen, mit denselben ungesehenen Eingaben, Modell- und Provider-Einstellungen und Limits. Bisherige Log- und CSV-Fälle als Regressionstests behalten; zusätzlich echte CSV-Varianten mit korrekt quotierten Feldern prüfen. Ergebnisse und Laufzeit pro Paar ausweisen. Den Champion erst nach beiden Vergleichen aktualisieren.
3. **Ergebnis zurückgeben:** Infinity erhält die gemessenen Unterschiede und den Grund für Annahme oder Ablehnung als normale Zieleingabe, nicht als System-Prompt-Regel. Der Versuch zeigt, ob der ältere Elternteil bei diesem Ziel die bessere Ausgangsbasis war. Erst bei wiederholbarem Vorteil lohnt sich eine automatische Elternwahl.

Nicht übernehmen: DGM-spezifische Coding-Workflows oder die große Benchmark-Schleife. Für den ersten Versuch reichen zwei Eltern und ein externer Grader. Die vorhandene Isolierung der Bewertung beibehalten; der Wachstumscontainer hat im aktuellen Lab weiterhin Zugriff auf die kopierte Claude-Anmeldung.
