# isle-map.bat is an interactive console program, not a reusable module, so the
# module-authoring rules below do not apply. Everything else stays on, including
# the Windows PowerShell 5.1 syntax check.
@{
    ExcludeRules = @(
        'PSAvoidUsingWriteHost'                        # it talks to a person at a console
        'PSAvoidUsingPositionalParameters'             # private helper functions
        'PSUseSingularNouns'
        'PSUseShouldProcessForStateChangingFunctions'
        'PSAvoidUsingEmptyCatchBlock'                  # best-effort goodbye on a closing socket
        'PSAvoidUsingInvokeExpression'                 # the tests load the .bat the way the .bat loads itself
    )
    Rules = @{
        PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1') }
    }
}
