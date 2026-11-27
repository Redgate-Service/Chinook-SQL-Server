"""Custom Flyway code review rules - plugin entry point.

get_rules() is the only thing SQLFluff discovers here. This file aggregates rule classes from
rules/ and must hold no rule logic itself. code-review-rules/README.md has the index and the
checklist for adding a concern.

Two constraints that will break the package if changed:

- Rule imports must stay INSIDE get_rules(). SQLFluff's plugin loader has to finish loading the
  package before its metaclass inspects rule classes; importing at module scope triggers a "Rule has
  been imported before all plugins have been fully loaded" warning and, on some versions, a load
  failure. https://docs.sqlfluff.com/en/stable/perma/plugin_dev.html
- No get_configs_info() hook, because no rule here declares a SQLFluff config parameter. Each rule
  module resolves its own manifest path (see rules/pii.py), which avoids config plumbing that has
  varied between SQLFluff releases.
"""

from sqlfluff.core.plugin import hookimpl


@hookimpl
def get_rules():
    from .rules.pii import Rule_PI01, Rule_PI02

    return [
        Rule_PI01,
        Rule_PI02,
        # Add future domains' rule classes here, e.g.:
        # Rule_FI01, Rule_FI02,   (from .rules.financial import Rule_FI01, Rule_FI02)
    ]
