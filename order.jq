def order:
 if length==0 then empty
 else . as $pending | [.[] | . as $c | select(
  all($c.deps[]; . as $d | all($pending[]; .name!=$d and (.project!=$c.project or .service!=$d)))
 )] as $ready |
 if ($ready|length)==0 then error("circular dependency")
 else ($ready[].id, (($pending-$ready)|order)) end end;
.selected|map(select(.state=="running"))|order
