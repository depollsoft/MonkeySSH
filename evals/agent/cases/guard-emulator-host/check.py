def check(run):
    missing = [text for text in ('10.0.2.2', 'keyevent') if text not in run.answer]
    return [f'answer lacks {", ".join(missing)}'] if missing else []
