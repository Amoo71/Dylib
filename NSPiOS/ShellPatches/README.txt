NSPiOS-eigene Änderungen an der Spiel-Shell (git-Diffs gegen den nxnative-Baum, den scripts/build_shell.sh zusammensetzt).
Sie gelten nur für die selbst gebaute Shell, also für Spiele ohne Profil.

0005-shader-prep-same-options-used-first.patch
  Die Vorbereitungsseite kompiliert mit denselben Optionen wie das Spiel (preserveInvariance, mathMode relaxed). Ohne sie
  passte der System-Cache nicht, und das Spiel kompilierte beim Laden alles ein zweites Mal. Kennt das Gerät schon benutzte
  Shader (pso_user.tsv), wartet die Seite nur auf diese, und nie länger als 3 min (DM_SHADER_PREP_MAX_S); der Rest folgt
  einzeln im Hintergrund, während das Spiel läuft (Pause, sobald das Gerät heiß wird).
