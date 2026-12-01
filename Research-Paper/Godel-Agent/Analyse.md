# Gödel Agent und Infinity

Xunjian Yin, Xinyi Wang, Liangming Pan, Li Lin, Xiaojun Wan und William Yang Wang. *Gödel Agent: A Self-Referential Agent Framework for Recursively Self-Improvement*. ACL 2025, S. 27890–27913. Die lokale PDF ist eine unveränderte Kopie unter CC BY 4.0. [PDF](goedel-agent.pdf) · [ACL Anthology](https://aclanthology.org/2025.acl-long.1354/)

## Was sich übertragen lässt

Der Gödel Agent kann sowohl seinen Aufgabenlöser als auch den Code verändern, mit dem er weitere Änderungen entscheidet (§§ 3–4). Änderungen wirken ab dem nächsten rekursiven Aufruf. Infinity kommt dieser Idee im laufenden SBCL-Image bereits nahe. Es kann Definitionen auswerten, den eigenen Loop ändern, Quellstände aktivieren und zu einer gespeicherten Revision zurückkehren. Die Darwin Gödel Machine ergänzt diese Sicht um verzweigte Abstammung und externe Selektion. Beide Ansätze treffen sich bei Infinity im Lab, das einen gespeicherten Körper frisch startet und dessen Ergebnisse von außen misst. [Infinitys Kernidee](../../README.md#core-idea) · [Analyse zur Darwin Gödel Machine](../Darwin-Godel-Machine/Analyse.md)

Für Infinity ist § 6.2 besonders relevant. Von 100 Optimierungsläufen auf MGSM zeigten 92 vorübergehende Leistungseinbrüche, 14 endeten unter dem Startwert und 4 brachen ab. Die Autoren führen Abbrüche vor allem auf Änderungen am eigenen Verbesserungsmodul zurück. Vorübergehend schwache Ergebnisse gehören damit zum beobachteten Suchverlauf. Ein kaputter Loop kann dagegen alle weiteren Versuche verhindern. § 4.2 behandelt Fehler deshalb als Feedback für den nächsten Schritt. Die Ablation in § 6.1 zeigt für MGSM einen größeren Rückgang beim Weglassen der Fehlerbehandlung als beim Weglassen des Code- oder Modellaufrufs. [Paper, §§ 4.2 und 6](goedel-agent.pdf#page=5)

Die Genauigkeiten hängen von Aufgabe, Ausgangspolitik und Modellbudget ab. Auf MGSM erreicht Gödel-base in Tabelle 1 64,2 % gegenüber 53,4 % für Meta Agent Search. Bei GPQA liegen die Werte mit 34,9 % und 34,6 % nahe beieinander. Gödel-free zieht unter anderem stärkere Modelle hinzu. Diese Ergebnisse zeigen, was unter den jeweiligen Versuchsbedingungen möglich war. Für Infinity ergibt sich daraus keine gemessene Steigerung der Lösungsrate. Die Aufgabenstrategien aus den Fallstudien, zusätzliche Modellwerkzeuge und den Planungs-Prompt haben wir ausgelassen. Sie würden dem Bootstrap Fähigkeiten oder Vorgehensweisen vorgeben. [Paper, §§ 5–7](goedel-agent.pdf#page=6)

## Versuch 1 – den laufenden Loop vor einer defekten Aktivierung bewahren

**Hypothese.** Der laufende Validator muss den Funktionstest einer Änderung selbst mitbringen. Sonst kann eine Änderung am Code für die Selbstverbesserung gleichzeitig den Test abschalten, der diesen Code prüfen soll.

**Versuch.** In einem temporären Workspace ersetzt eine kompilierbare Erweiterung `run-model-step` durch eine Funktion, die einen Fehler meldet. Sie ersetzt zugleich `infinity-core-smoke-test` durch eine Funktion, die sofort `t` zurückgibt. Mit dem Ausgangsstand `4e62b4e` akzeptieren `check` und `activate` die Erweiterung. Nach der Änderung erzeugt der laufende Validator den Code für denselben simulierten Turn vor dem Start des Prüfprozesses. Der Kindprozess prüft den Kandidaten mit diesem Code und meldet den absichtlich ausgelösten Fehler. Beide Operationen lehnen die Änderung ab. Die aktive Funktionsdefinition, die Revisionsnummer und die Datei `CURRENT` bleiben auf dem vorherigen Stand. Reguläre Aktivierung und Rollback sind ebenfalls in der Suite abgedeckt. [Validator](../../src/lisp-runtime.lisp) · [Regressionstest](../../tests/lisp-runtime.lisp)

**Entscheidung.** Beibehalten. Die Prüfung deckt einen konkreten Ausfallpfad ab und der Kandidat kann weiterhin Änderungen an der Validierung für spätere Revisionen vornehmen. Der Versuch prüft einen simulierten Turn in einem frischen SBCL-Prozess. Zustände, die ausschließlich im laufenden Image existieren, liegen außerhalb dieses Tests.

## Versuch 2 – Effizienz auf denselben Eingaben messen

**Hypothese.** Wenn ein Körper eine Eingabe auslässt, kann das Rechnen mit den Medianen seiner eigenen gelösten Eingaben einen Effizienzgewinn vortäuschen. Die Nachprüfung aus `7dd7c02` lässt einen einzelnen Aussetzer zu und macht diesen Unterschied auch für die Beförderung relevant.

**Kontrollierter Vergleich.** Zwei Aufgaben mit je drei gepaarten Eingaben. Der Herausforderer zeigt auf einer Aufgabe einen wiederholten Kostenvorteil. Auf der anderen scheitert er einmal. Beide lösen alle Eingaben der Nachprüfung. Vorher standen `$0.040` für den Champion und `$0.028` für den Herausforderer im Urteil. Das ergab 30 % Ersparnis und eine Beförderung. Auf den fünf Eingaben, die beide in der ersten Runde lösten, stehen `$0.030` und `$0.028`. Die Ersparnis von 6,7 % unterschreitet die bestehende Schwelle von 10 %. Der Herausforderer qualifiziert sich nicht. [Grader](../../lab/measurement.py) · [Regressionstest](../../lab/test_measurement.py)

**Replay archivierter OpenCode-Go-Läufe.** Die gespeicherten Einzelergebnisse aus `.lab/opencode/measure/` wurden ohne neue Modellaufrufe erneut ausgewertet. Die bisherigen Gesamtscores kamen unverändert heraus. Die Kosten in der Tabelle sind die Summe der Aufgabenmediane. Pro Körper stehen zuerst die jeweils selbst gelösten und danach die gemeinsam gelösten Eingaben.

| Vergleich | Gelöst, Champion / Kind | Champion vorher → gepaart | Kind vorher → gepaart |
| --- | --- | ---: | ---: |
| `g14-b` gegen `g16-a` | 11/12 · 12/12 | $0.008141 → $0.008141 | $0.007200 → $0.007429 |
| `g14-b` gegen `g16-b` | 12/12 · 11/12 | $0.006769 → $0.007307 | $0.007153 → $0.007153 |

Bei `g16-a` schrumpft der scheinbare Kostenvorteil von 11,6 % auf 8,7 %. Bei `g16-b` dreht sich ein scheinbarer Kostennachteil von 5,7 % zu einem kleinen Vorteil von 2,1 %. Die archivierten Vergleiche stammen aus der Zeit vor der Nachprüfung. Daraus lässt sich keine nachträgliche Beförderungsentscheidung ableiten. [Bericht zum ursprünglichen Lauf](../../BOOTSTRAP.md)

**Entscheidung.** Beibehalten. Die Beförderung misst Budget und Zeit auf gemeinsam gelösten Eingaben der ersten Runde. Die Nachprüfung bleibt ein Maß für Korrektheit. Die einzelnen Lösungen, Gesamtwerte und gepaarten Werte stehen im Bericht. Die Wachstumsziele beschreiben die Bewertung als Fakt. Die beiden Versuche messen Robustheit und eine fairere Auswahl. Ein längerer Wachstumslauf müsste separat zeigen, wie sich das auf die Qualität einer Abstammungslinie auswirkt. [Bewertungsablauf](../../EVOLUTION-LAB.md)

## Erneut prüfen

```bash
sbcl --script tests/run.lisp lisp-runtime
PYTHONPATH=lab python3 -m unittest test_lab test_measurement
```
