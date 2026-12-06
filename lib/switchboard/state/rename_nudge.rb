# frozen_string_literal: true

require "json"

module Switchboard
  # The agent self-naming nudge (#92). When a workspace still carries a generated
  # placeholder name (Placeholder.generated?) and the project has `auto_rename` on,
  # switchboard nudges the running agent to `switchboard rename <name>` — naming the dir
  # AND its branch (#94). The agent has the live conversation context, so it names from
  # what the work actually is, not a stale artifact.
  #
  # TWO triggers, because a single SessionStart plant is structurally easy to defer past
  # (it fires before the agent knows anything, then never again — the moment of maximum
  # understanding has no reminder):
  #   1. SessionStart (decide/context_json) — the soft plant: an `additionalContext`
  #      instruction, deferred ("once you understand…") so it can't name off a vague
  #      opening message.
  #   2. Stop (decide_stop/stop_json) — the backstop: when the agent tries to END a turn
  #      still on a placeholder (the point of max context, about to walk away), block the
  #      stop once and feed back an imperative reminder. This is what makes "you can't
  #      miss it" true. Both self-clear the instant the workspace is renamed (placeholder
  #      ⇒ false).
  #
  # The decisions are pure functions over a seam; HookCommands.rename_nudge wires the config / cwd
  # / event payload around them and prints the payload.
  module RenameNudge
    module_function

    # SessionStart sources worth nudging on. An unknown/missing source is excluded —
    # which also rejects a malformed/empty stdin payload (source ⇒ nil). `startup` is in:
    # the instruction self-gates ("once you understand…"), so planting it early is
    # harmless and covers a session that never resumes. `fork` (Claude ≥ 2.1.214, Codex ≥
    # 0.155; both used to report a fork as resume/startup) is a resume under a new session
    # id. `clear` and `compact` both drop the earlier plant out of context, so both re-plant.
    SOURCES = %w[startup resume fork clear compact].freeze

    # Pure gate: nudge only when auto_rename is on, the workspace is still a
    # placeholder, and the session boundary is one we act on.
    def decide(auto_rename:, placeholder:, source:)
      auto_rename && placeholder && SOURCES.include?(source)
    end

    # Stop-hook gate (the backstop). Same auto_rename + placeholder gate, but keyed on
    # `stop_hook_active` — Claude's own loop guard, true when this Stop already resumed
    # from our block. We require it EXPLICITLY false (fail-closed): block the real first
    # stop, but a missing/garbled flag (malformed stdin, or a runner that doesn't send
    # it) reads as "don't block" — the safe direction, since blocking on an absent flag
    # would never see a `true` to release it and could trap the agent unable to stop. So
    # we block at most ONCE per stop-chain (nudge, don't nag): the agent renames
    # (placeholder ⇒ false, never fires again) or, if it genuinely can't yet, stops
    # cleanly on the second pass (stop_hook_active ⇒ true).
    def decide_stop(auto_rename:, placeholder:, stop_hook_active:)
      auto_rename && placeholder && stop_hook_active == false
    end

    # The standing instruction. The opt-in clause is the load-bearing part: the project
    # turned `auto_rename` ON, so naming the workspace is the agent's JOB here, not a
    # decision to surface to the user. Without that framing a helpful agent treats the
    # name as the user's call and ASKS ("what should I call this?") — which drags the
    # user into a chore they delegated AND, because the question ends the turn on a
    # placeholder, makes them see the Stop backstop (a silent guard, not a prompt). So
    # the message says outright: pick the name yourself, don't ask. The "you can rename
    # again later" clause closes the loop — picking now is low-stakes because a user who
    # wants a different name can just say so and the agent redoes it (rename is idempotent
    # and safe).
    #
    # "Once you understand what this work is" stops a premature name off the opening
    # message; "don't end the session on a placeholder name" sets the deadline the Stop
    # backstop then enforces; the collision aside covers the :branch_exists path.
    #
    # The descriptiveness clause is a deliberate counterweight. With NO length guidance the
    # agent fills the vacuum with two compounding terseness priors — its git-branch instinct
    # (the name becomes a branch, so kebab-case 1–2 tokens) and mimicry of the short
    # `adjective-noun-hex` placeholder it's literally replacing — and names far terser than is
    # useful (the daily complaint: every name two words). So the message names the SHAPE it
    # wants outright — a few-word hyphenated phrase, with a concrete example — rather than
    # leaving length to instinct.
    #
    # The "safe while you're working here" clause preempts a real failure mode (#101):
    # a careful agent reasons that `switchboard rename` moves the worktree dir out from
    # under its own running shell and so DEFERS the rename to avoid stranding itself.
    # Nothing moves — a rename changes only the name, the branch and the session — but
    # that's invisible unless the nudge says so.
    #
    # A folder session has no branch, so its texts never mention one.
    def message(leaf, folder: false)
      "#{leaf} is a placeholder name. This project opted into agent self-naming, so " \
        "choosing the name is your job here — don't ask the user what to call it. Once " \
        "you understand what this work is, run `switchboard rename <name>`, picking the " \
        "name yourself from what the work actually is — a descriptive, hyphenated name of " \
        "a few words (e.g. `oauth-token-refresh`) beats a single terse word, so don't " \
        "over-compress it (pick another if that name's taken). " \
        "Renaming is safe while you're working here — it changes only the #{folder ? 'name and' : 'name, branch and'} " \
        "session, never this folder, and you can rename again later if the " \
        "user wants something different. Don't end the session on a placeholder name — " \
        "if you don't know the right name yet, rename the moment you do."
    end

    # The Stop-hook block reason. Imperative, because it fires exactly when the agent is
    # walking away: Claude keeps the turn alive and feeds this back to the model. The
    # "say why" escape keeps a genuinely-can't-name-yet turn from being stuck (the loop
    # guard lets that second stop through regardless).
    def stop_message(leaf, folder: false)
      "#{folder ? 'This workspace is' : 'This workspace and its branch are'} still on the placeholder name `#{leaf}`. " \
        "Before you finish, name #{folder ? 'it' : 'them'}: run `switchboard rename <name>` — a descriptive " \
        "few-word hyphenated name beats a terse one-word slug (pick another if that " \
        "name's taken). Renaming is safe right now — it changes only the #{folder ? 'name' : 'name, branch'} " \
        "and session, never this folder. If you truly can't name it " \
        "yet, say why — otherwise rename now."
    end

    # The SessionStart stdout payload Claude reads (its `additionalContext` is merged
    # into the model's context), as a single JSON string.
    def context_json(leaf)
      session_start_json(message(leaf))
    end

    # Any SessionStart context text in that payload shape (HookCommands.rename_nudge joins the
    # rename and agent-dispatch instructions into one).
    def session_start_json(text)
      JSON.generate(
        "hookSpecificOutput" => {
          "hookEventName" => "SessionStart",
          "additionalContext" => text
        }
      )
    end

    # The Stop stdout payload: `decision: block` keeps the turn alive and feeds `reason`
    # to the model. Same stdout-only / exit-0 contract as context_json.
    def stop_json(leaf, folder: false)
      JSON.generate("decision" => "block", "reason" => stop_message(leaf, folder: folder))
    end
  end
end
