# PSScriptAnalyzer settings for thor-traffic: run with tests\lint.ps1 (CI does).
# Every rule runs except the ones below, each left out for a stated reason. Errors and warnings fail the lint.
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        'PSUseApprovedVerbs'                          # a script's own helpers (Lease-Busy, Cop-Pass) are named for what they are, not exported cmdlets
        'PSUseSingularNouns'                          # same: Get-Leases returns leases
        'PSUseShouldProcessForStateChangingFunctions' # internal helpers of a CLI, not cmdlets with -WhatIf
        'PSAvoidUsingWriteHost'                       # the tool is a console program: coloured status lines are its output
        'PSAvoidUsingPositionalParameters'            # Join-Path a b and the like read better positionally
        'PSAvoidUsingEmptyCatchBlock'                 # each one is a deliberate best effort (a log write, a delete of a temp file), reviewed
        'PSUseUsingScopeModifierInNewRunspaces'       # flags Start-Job blocks that take their values through param(), which is correct
        'PSReviewUnusedParameter'                     # misses parameters read through $PSBoundParameters and by nested functions
        'PSAvoidOverwritingBuiltInCmdlets'            # the suites' own Wait-Job helper, local to each test script
        'PSAvoidReservedWordsAsFunctionNames'         # the suites' own Until helper
        'PSAvoidUsingInvokeExpression'                # run-tests evaluates the built-in profile table from lib\profile.ps1 to compare it with the file
        'PSUseDeclaredVarsMoreThanAssignments'        # thor.ps1 and lib\ share one script scope; the rule reads one file at a time and calls every shared variable unused
    )
    Rules        = @{
        PSAvoidUsingCmdletAliases = @{ allowlist = @('Job') }   # the suites' own Job helper, not Get-Job
    }
}
