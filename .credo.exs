# Credo configuration.
#
# Two configs run the same checks:
#
#   * "default" — production code under `lib/`, checked strictly, including
#     the nested-module alias suggestion.
#   * "tests" — test code under `test/`, checked strictly except for
#     `Credo.Check.Design.AliasUsage`. Test modules routinely call fully
#     qualified production modules (the style these suites were written in),
#     and the suggestion is unactionable noise there; it stays on for
#     production code, where module boundaries matter.
#
# `mix credo --strict` runs only the default (production) config, so the
# `test.ci` and `quality` aliases in `mix.exs` run both.

checks = [
  # Consistency checks
  {Credo.Check.Consistency.LineEndings},
  {Credo.Check.Consistency.SpaceAroundOperators},
  {Credo.Check.Consistency.SpaceInParentheses},
  {Credo.Check.Consistency.TabsOrSpaces},

  # Design checks
  {Credo.Check.Design.AliasUsage, [if_nested_deeper_than: 2, if_called_more_often_than: 0]},
  {Credo.Check.Design.TagFIXME},
  {Credo.Check.Design.TagTODO, exit_status: 2},

  # Readability checks
  {Credo.Check.Readability.AliasOrder},
  {Credo.Check.Readability.FunctionNames},
  {Credo.Check.Readability.LargeNumbers},
  {Credo.Check.Readability.MaxLineLength, max_length: 120},
  {Credo.Check.Readability.ModuleAttributeNames},
  {Credo.Check.Readability.ModuleDoc},
  {Credo.Check.Readability.ParenthesesInCondition},
  {Credo.Check.Readability.ParenthesesOnZeroArityDefs},
  {Credo.Check.Readability.PreferImplicitTry},
  {Credo.Check.Readability.PredicateFunctionNames},
  {Credo.Check.Readability.RedundantBlankLines},
  {Credo.Check.Readability.StringSigils},
  {Credo.Check.Readability.UnnecessaryAliasExpansion},
  {Credo.Check.Readability.VariableNames},

  # Refactoring checks
  {Credo.Check.Refactor.CondStatements},
  {Credo.Check.Refactor.CyclomaticComplexity, max_complexity: 12},
  {Credo.Check.Refactor.FunctionArity},
  {Credo.Check.Refactor.Nesting, max_nesting: 3},
  {Credo.Check.Refactor.UnlessWithElse},

  # Warnings checks
  {Credo.Check.Warning.ApplicationConfigInModuleAttribute},
  {Credo.Check.Warning.Dbg},
  {Credo.Check.Warning.IExPry},
  {Credo.Check.Warning.IoInspect},
  {Credo.Check.Warning.OperationOnSameValues},
  {Credo.Check.Warning.UnusedEnumOperation},
  {Credo.Check.Warning.UnusedFileOperation},
  {Credo.Check.Warning.UnusedKeywordOperation},
  {Credo.Check.Warning.UnusedListOperation},
  {Credo.Check.Warning.UnusedPathOperation},
  {Credo.Check.Warning.UnusedRegexOperation},
  {Credo.Check.Warning.UnusedStringOperation},
  {Credo.Check.Warning.UnusedTupleOperation}

  # Disabled by default but available
  # {Credo.Check.Design.DuplicatedCode},
  # {Credo.Check.Readability.Specs},
]

%{
  configs: [
    %{
      name: "default",
      files: %{
        included: ["lib/"],
        excluded: []
      },
      plugins: [{ExDNA.Credo, []}],
      requires: [],
      strict: true,
      parse_timeout: 5000,
      checks: %{
        enabled: checks,
        disabled: []
      }
    },
    %{
      name: "tests",
      files: %{
        included: ["test/"],
        excluded: []
      },
      plugins: [{ExDNA.Credo, []}],
      requires: [],
      strict: true,
      parse_timeout: 5000,
      checks: %{
        enabled: checks,
        disabled: [{Credo.Check.Design.AliasUsage, []}]
      }
    }
  ]
}
