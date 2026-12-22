NSPiOS-eigene Änderungen an der Spiel-Shell (git-Diffs gegen den nxnative-Baum, den scripts/build_shell.sh zusammensetzt).
Sie gelten nur für die selbst gebaute Shell, also für Spiele ohne Profil.

0005-shader-prep-same-options-used-first.patch
  Die Vorbereitungsseite kompiliert mit denselben Optionen wie das Spiel (preserveInvariance, mathMode relaxed). Ohne sie
  passte der System-Cache nicht, und das Spiel kompilierte beim Laden alles ein zweites Mal. Beim ersten Mal wartet
  die Seite auf alle Shader (schon benutzte zuerst, Knopf „Jetzt spielen“ jederzeit, der nächste Start macht weiter).
  Danach steht der Merker Library/Application Support/nspios-metal/full-<iOS>: Fertiges kommt in Sekunden aus dem Cache,
  und die Seite wartet nie länger als 3 min (DM_SHADER_PREP_MAX_S). Im selben Ordner liegt eine per clonefile gemachte
  Kopie von Metals Cache, die vor dem Start zurückkommt, wenn das System ihn verworfen hat (DM_METAL_CACHE_KEEP=0: aus).

0006-async-scene-pipelines.patch
  DM_PSO_ASYNC=1 (aus, wenn nicht gesetzt; Schalter „Nicht auf neue Shader warten“ in den Einstellungen eines Spiels):
  Zeichnet das Spiel etwas in die Szene (indiziert, mehr als 6 Indizes, mit Farb- und Tiefenziel, nur Vertex + Fragment)
  und fehlt dafür noch eine Shader-Bibliothek oder Pipeline, wird sie im Hintergrund gebaut und das Objekt so lange
  ausgelassen, statt das Bild anzuhalten. Vollbild-Durchgänge, Compute, Transform Feedback und Oberflächen warten wie
  bisher: dort bliebe sonst ein falsches Bild stehen. Log: „DM_PSO_ASYNC: N draws left out so far“.
