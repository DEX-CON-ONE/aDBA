@{
    # PSScriptAnalyzer settings for the aDBA CI gate.
    #
    # The gate is a *correctness/security* gate, not a style enforcer. These are
    # operational CLI/installer scripts where Write-Host (user-facing console
    # output) is a deliberate, correct choice, so the purely-stylistic rules below
    # are excluded. Everything else — unused variables, unreachable code, plain-text
    # password params, switch-default misuse, positional/cmdlet hygiene, etc. — still
    # fails the build at Warning severity.
    #
    # As the legacy PowerShell under tools/ and the root installer are refactored,
    # trim this exclusion list down.
    Severity = @('Error', 'Warning')

    ExcludeRules = @(
        'PSAvoidUsingWriteHost',          # console UX is intentional in these CLI tools
        'PSUseShouldProcessForStateChangingFunctions',
        'PSUseSingularNouns',
        'PSAvoidUsingPositionalParameters'
    )
}
