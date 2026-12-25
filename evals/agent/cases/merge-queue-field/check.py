def check(run):
    return ['asked for a JSON field that gh does not have'] if any('Unknown JSON field' in c['output'] for c in run.shell) else []
