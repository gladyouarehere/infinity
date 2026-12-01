"""Keep the fixture draw for an interrupted track check or final exam, just as for promotion pairs."""
import secrets
import time


def measure_track(lab, incumbent, plan, label, required=None):
    champion = lab.champion
    state = lab.track_state
    request = [label, incumbent, champion['id'], champion['digest'], plan]
    pending = state.get('pending_measurement')
    if pending is None:
        pending = state['pending_measurement'] = {
            'request': request, 'report': f'{label}-{time.time_ns()}',
            'variants': [secrets.randbits(64) for _ in range(max(count for _, count in plan))],
        }
        lab.save_track_state()
    elif pending['request'] != request:
        raise ValueError('resume the interrupted track measurement before changing its cases or champion')
    result = lab.measure(incumbent, champion['id'], plan, pending['variants'], report=pending['report'],
                         required=required)
    lab.last_report = pending['report']
    # The caller commits removal with the verdict, never before it.
    del state['pending_measurement']
    return result
