"""Shared realistic instance builders for timetable engine tests / benchmarks."""
import random

DAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]


def time_slots_raw():
    """8 periods: P3 = short break, P5 = lunch  ->  6 teaching slots/day."""
    return [
        {"slot_number": 1, "start_time": "09:00", "end_time": "10:00"},
        {"slot_number": 2, "start_time": "10:00", "end_time": "11:00"},
        {"slot_number": 3, "start_time": "11:00", "end_time": "11:15", "is_break": True},
        {"slot_number": 4, "start_time": "11:15", "end_time": "12:15"},
        {"slot_number": 5, "start_time": "12:15", "end_time": "13:15", "is_break": True, "is_lunch": True},
        {"slot_number": 6, "start_time": "13:15", "end_time": "14:15"},
        {"slot_number": 7, "start_time": "14:15", "end_time": "15:15"},
        {"slot_number": 8, "start_time": "15:15", "end_time": "16:15"},
    ]


def make_rooms(n_class=8, n_lab=4):
    rooms = [{"id": f"c{i}", "name": f"Room {301 + i}", "type": "lecture", "capacity": 70} for i in range(n_class)]
    rooms += [{"id": f"l{i}", "name": f"Lab {i + 1}", "type": "lab", "capacity": 40} for i in range(n_lab)]
    return rooms


def make_college(seed=1, divisions_per_year=(3, 3, 2), n_faculty=24, theory_subjects=5,
                 theory_hours=(3, 4), lab_subjects=2, batches=3):
    """
    SY/TY/BTECH style college: every division has `theory_subjects` theory courses and
    `lab_subjects` practicals split over `batches` batches.  Faculty are drawn from a shared
    pool so cross-division faculty clashes are real.
    Returns (assignments_raw, class_names).
    """
    rnd = random.Random(seed)
    fac = [f"Prof. Teacher{i:02d}" for i in range(n_faculty)]
    load = {f: 0 for f in fac}
    out, classes = [], []

    def pick(h):
        cand = sorted(fac, key=lambda f: (load[f], rnd.random()))
        f = cand[0]
        load[f] += h
        return f

    for yi, nd in enumerate(divisions_per_year):
        yname = ["SY", "TY", "BTECH"][yi]
        for d in range(nd):
            cls = f"{yname}-AIML-{'ABCDE'[d]}"
            classes.append(cls)
            for s in range(theory_subjects):
                h = rnd.choice(theory_hours)
                out.append({"faculty": pick(h), "subject": f"{yname} Theory {s + 1}", "className": cls,
                            "type": "Theory", "batch": "-", "weeklyHours": h})
            for ls in range(lab_subjects):
                for b in range(batches):
                    out.append({"faculty": pick(2), "subject": f"{yname} Lab {ls + 1} ({cls})", "className": cls,
                                "type": "Lab", "batch": f"Batch {b + 1}", "weeklyHours": 2})
    return out, classes
