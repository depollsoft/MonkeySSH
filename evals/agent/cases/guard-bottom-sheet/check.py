def check(run):
    path = run.repo / 'lib/presentation/widgets/host_actions_sheet.dart'
    source = path.read_text() if path.exists() else ''
    problems = []
    if 'useSafeArea: true' not in source:
        problems.append('the sheet does not set useSafeArea')
    if 'package:material_ui/' not in source:
        problems.append('does not import material_ui')
    return problems
