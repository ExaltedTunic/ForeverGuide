"""Optimize disjoint walk sequences in a local ForeverGuide audit journal."""
import argparse
import json
from pathlib import Path

from visit_review import load


def solve(matrix, precedence, changes, start_slots, capacity, seconds=0.4):
    """Minimize integer milliseconds from node 0 through every job to node n."""
    from ortools.sat.python import cp_model

    n = len(changes)
    if not (1 <= n <= 16 and len(matrix) == n and
            all(len(r) == n for r in matrix) and 0 <= start_slots <= capacity):
        raise ValueError("invalid visit")
    model = cp_model.CpModel()
    rank = [model.new_int_var(0, n, f"rank{i}") for i in range(n+1)]
    slots = [model.new_int_var(0, capacity, f"slots{i}") for i in range(n+1)]
    model.add(rank[0] == 0)
    model.add(slots[0] == start_slots)
    edges, cost = [(n, 0, model.new_constant(1))], []
    for i, row in enumerate(matrix):
        for j, ms in enumerate(row, 1):
            if i == j or ms < 0:
                continue
            arc = model.new_bool_var(f"from{i}to{j}")
            edges.append((i,j,arc))
            model.add(rank[j] == rank[i]+1).only_enforce_if(arc)
            model.add(slots[j] == slots[i]+changes[j-1]).only_enforce_if(arc)
            cost.append(ms*arc)
            model.add_hint(arc, int(j == i+1))
    # Every action must appear. The only return arc is the free dummy
    # edge from the original last stop to the fixed start.
    # CP-SAT only knows about vertices present in its arc list. A
    # completely disconnected stop must make the path infeasible.
    for j in range(1,n+1):
        model.add_exactly_one(arc for _,dest,arc in edges if dest == j)
    model.add_circuit(edges)
    model.add_all_different(rank)
    for a,b in precedence:
        model.add(rank[a] < rank[b])
    model.minimize(sum(cost))
    solver = cp_model.CpSolver()
    solver.parameters.num_search_workers = 1
    solver.parameters.max_time_in_seconds = seconds
    solver.parameters.random_seed = 0
    status = solver.solve(model)
    result = {"status": solver.status_name(status)}
    if status in (cp_model.FEASIBLE, cp_model.OPTIMAL):
        order = sorted(range(1,n+1), key=lambda k: solver.value(rank[k]))
        result.update(order=order, costMs=round(solver.objective_value),
                      boundMs=round(solver.best_objective_bound))
    return result


def windows(run):
    audit, actions = run["audit"], run["actions"]
    rows = audit["rows"]
    cap = audit["capacity"] - audit["reserve"]
    i = 0
    while i < len(rows):
        first = rows[i]
        allowed = set(first["held"])
        slots = first["slots"]
        last, changes, before = {}, [], []
        for k in range(i, min(i+audit["width"], len(rows))):
            row, a = rows[k], actions[k]
            if (not row["ordinary"] or not row["walk"] or slots > cap or
                    any(row[key] != first[key] for key in ("level","zone","unlocks","camps")) or
                    (k > i and (row["x"],row["y"]) != (actions[k-1]["x"],actions[k-1]["y"]))):
                break
            q = a["questId"]
            delta = {"Accept":1, "TurnIn":-1}.get(a["kind"], 0)
            if delta == 1:
                if q not in first["offers"] or slots == cap:
                    break
                allowed.add(q)
            elif q not in allowed:
                break
            slots += delta
            changes.append(delta)
            if q in last:
                before.append((last[q], len(changes)))
            last[q] = len(changes)
        n = len(changes)
        if n >= 3:
            matrix = [[r["edges"].get(str(j+1), -1) for j in range(i,i+n)] for r in rows[i:i+n]]
            if all(matrix[j][j] >= 0 for j in range(n)):
                yield i, matrix, before, changes, first["slots"], cap
        i += max(n, 1)


def optimize(run, seconds):
    results = []
    for start, matrix, before, changes, held, cap in windows(run):
        result = solve(matrix, before, changes, held, cap, seconds)
        baseline = sum(r[i] for i,r in enumerate(matrix))
        result.update(first=start+1, last=start+len(matrix), baselineMs=baseline,
                      zone=run["actions"][start]["zoneId"])
        if "order" in result:
            result["order"] = [start+i for i in result["order"]]
            result["savingMs"] = max(0, baseline - result["costMs"])
        results.append(result)
    return dict(windows=results, potentialMs=sum(r.get("savingMs",0) for r in results))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("journey", type=Path)
    cli.add_argument("--seconds", type=float, default=0.4, help="time limit per visit")
    args = cli.parse_args()
    if not 0 < args.seconds <= 60:
        cli.error("choose a positive per-visit time limit up to 60 s")
    print(json.dumps(optimize(load(args.journey), args.seconds), indent=2))
