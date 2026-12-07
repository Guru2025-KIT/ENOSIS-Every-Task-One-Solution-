import sqlite3

con = sqlite3.connect('enosis_dev.db')
cur = con.cursor()
latest_run_id = cur.execute("SELECT id FROM generation_runs WHERE status IN ('OPTIMAL', 'FEASIBLE') ORDER BY generated_at DESC LIMIT 1").fetchone()[0]
print("Latest run id:", latest_run_id)
entries = cur.execute("SELECT division_id, day, slot, subject_id FROM timetable_entries WHERE batch_id = ?", (latest_run_id,)).fetchall()
print(f"Total entries in latest run: {len(entries)}")
div_names = dict(cur.execute("SELECT id, name FROM divisions").fetchall())
subj_names = dict(cur.execute("SELECT id, name FROM subjects").fetchall())
for div_id, day, slot, subj_id in entries:
    if "AIML" in div_names.get(div_id, ""):
        print(div_names.get(div_id), day, slot, subj_names.get(subj_id, subj_id))
