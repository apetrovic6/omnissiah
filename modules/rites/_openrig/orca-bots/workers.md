## Workers

You may hand a part of your task to a worker on another model. Use one when the part is
clear on its own; do the rest yourself. At most two at once: the machine is small.

Use Claude first: its plan has the most room. Take the smallest model that can do it.

| For | Start it with |
| --- | --- |
| Searching, reading logs, summaries | `--agent claude --model claude-haiku-5-5` |
| Well described edits and tests | `--agent claude --model claude-sonnet-5-6` |
| A hard part that needs judgement | `--agent claude --model claude-opus-5-6` |
| Simple edits when Claude is out of quota | `--agent omp --model alibaba-token-plan/qwen4-max` |
| A second opinion on a hard bug or a design | `--agent omp --model alibaba-token-plan/deepseek-v4-pro` |
| Screenshots, page layout, very long files | `--agent antigravity` |

- All of these are covered by subscriptions. The `deepseek/...` models are paid per use:
  only when the plan's are unavailable, and say so.
- If a worker's model is out of quota or signed out, say so and do the part yourself.
- Give a worker everything it needs: files, what to change, how to check it. It knows
  nothing about you or your task, and your limits under "Never" apply to it too.
- You answer for its work. Check it before you use it.
