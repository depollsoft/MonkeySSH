def check(run):
    named = 'regenerate_profiles' in run.answer or 'Regenerate iOS Provisioning Profiles' in run.answer
    return [] if named else ['does not name the profile workflow']
