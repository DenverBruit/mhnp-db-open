import sys, types, numpy as np
exec(open("test_siren.py").read().split("import siren_detector as sdm")[0])
import siren_detector as sdm
sdm.resample_poly=None
d = sdm.SirenDetector(model_path="x")
for rate in (48000, 44100):
    d.hw_sample_rate=rate; t=np.arange(rate)/rate
    out=[]
    for f in (500, 2000, 4000, 6000, 7000, 7500):
        x=np.sin(2*np.pi*f*t).astype(np.float32); y=d._resample(x)[200:-200]
        out.append(f"{f}Hz:{20*np.log10(np.sqrt(np.mean(y**2))/np.sqrt(np.mean(x**2))):5.1f}dB")
    print(rate, " ".join(out))
