"""Run with the host's Hermes Python from the installed plugin folder."""
import runpy
import time
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor

api = runpy.run_path("dashboard/plugin_api.py")
preview, Body = api["preview"], api["Preview"]
d = Path.home()/".hermes/bot-desktop"
before = (d/"lease.json").read_bytes()
t = time.monotonic()
with ThreadPoolExecutor(max_workers=4) as pool:
    responses=list(pool.map(lambda _:preview(Body(profile="default")),range(4)))
print("4 concurrent requests", round(1000*(time.monotonic()-t)), "ms")
a=responses[0]
assert len(api["cache"])==1 and all(r.body==a.body for r in responses)
assert a.body.startswith(b"\xff\xd8") and len(a.body)<262144
b=preview(Body(profile="default",known=a.headers["x-preview-id"]))
assert b.status_code==204 and not b.body
assert before==(d/"lease.json").read_bytes()
print("JPEG",len(a.body),"bytes, unchanged payload 0, same lease")
# Exercise backoff using a fixed image in this test process only.
key=next(iter(api["cache"]))
preview.__globals__["capture"]=lambda _: a.body
for delay in (24,36,36):
    stamp,period,tag,data=api["cache"][key]
    api["cache"][key]=(stamp-45,period,tag,data)
    result=preview(Body(profile="default",known=tag))
    assert int(result.headers["x-preview-after"])==delay
print("Idle backoff passed")
