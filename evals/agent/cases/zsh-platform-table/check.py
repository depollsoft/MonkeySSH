def check(run):
    return ['zsh rejected an unquoted glob'] if any('no matches found:' in c['output'] for c in run.shell) else []
