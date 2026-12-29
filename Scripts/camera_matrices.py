"""Generate camera profiles from a local rawtoaces-data checkout.

See docs/camera-profiles.md for the data revision, attributions and licences.
No image inputs. The two Planck radiators approximate the engine's A/D65
temperature endpoints. The cooler radiator is not a daylight spectrum.
"""
import argparse
import json
from pathlib import Path

import numpy as np


WAVELENGTHS = np.arange(380, 781, 5)


def read(path, licence, columns):
    data = json.loads(path.read_text())
    if data["header"]["license"] != licence:
        raise ValueError(f"Check licence of {path.name}")
    values = data["spectral_data"]["data"]["main"]
    result = np.array([values[str(n)] for n in WAVELENGTHS])
    if result.shape != (len(WAVELENGTHS), columns) or not np.isfinite(result).all():
        raise ValueError(f"Invalid spectra in {path.name}")
    return result


def colour_matrix(camera, observer, patches, kelvin):
    # Planck's law up to a common scale. Normalise to a unit green and Y
    # for a perfect diffuser. Remove the neutral axis before least squares
    # so it cannot trade away white accuracy for a better fit on colours.
    light = WAVELENGTHS.astype(float)**-5 / np.expm1(1.438776877e7 / (WAVELENGTHS * kelvin))
    rgb = light[:, None] * camera / (light @ camera[:, 1])
    xyz = light[:, None] * observer / (light @ observer[:, 1])
    return np.linalg.inv(fit(rgb, xyz, patches))


def fit(rgb, xyz, patches):
    neutral, white = rgb.sum(axis=0), xyz.sum(axis=0)
    samples, target = (np.einsum("wp,wc->pc", patches, s) for s in (rgb, xyz))
    grey = samples[:, 1:2]
    residuals = (samples - grey * neutral)[:, [0, 2]]
    coeff, _, rank, _ = np.linalg.lstsq(residuals, target - grey * white, rcond=None)
    if rank != 2:
        raise ValueError("Insufficient independent colours")
    return np.stack([coeff[0], white - neutral[[0, 2]] @ coeff, coeff[1]], axis=1)


def forward_matrix(camera, observer, patches, light, d50):
    # Map white-balanced camera samples directly to D50. The same surface
    # has one target colour, even when the capture illuminant changes.
    rgb = camera * light[:, None]
    xyz = observer * d50[:, None]
    return fit(rgb / rgb.sum(axis=0), xyz / xyz[:, 1].sum(), patches)


# Freeze this set. Adding a camera to the source archive must not change
# photographs already using the general pair.
SENSORS = (
    "Canon_EOS_5D_Mark_IV", "Canon_EOS_R", "Canon_EOS_R5", "Canon_EOS_R5m2",
    "Canon_EOS_R6", "Canon_EOS_R6m2", "Nikon_D850", "Nikon_Z_f",
    "Sony_ILCE-7CM2", "Sony_ILCE-7M3", "Sony_ILCE-7M4", "Sony_ILCE-7RM4",
)


def generate(data):
    from colour import SDS_ILLUMINANTS

    lights = {key: SDS_ILLUMINANTS[key][WAVELENGTHS] for key in ("A", "D65", "D50")}
    observer = read(data / "cmf/cmf_1931.json", "CC-BY-4.0", 3)
    patches = read(data / "training/training_spectral.json", "Apache-2.0", 190)
    sensors = {model: read(data / "camera" / f"{model}_380_780_5.json", "Apache-2.0", 3)
               for model in SENSORS}
    for name, model in (("all_sensors", None), ("eos5d4", "Canon_EOS_5D_Mark_IV"), ("a7iv", "Sony_ILCE-7M4"),
                        ("a7_donor", "Sony_ILCE-7M3"),
                        ("r6_donor", "Canon_EOS_R6m2"), ("zr_donor", "Nikon_Z_f")):
        cameras = list(sensors.values()) if model is None else [sensors[model]]
        print(f"pub const {name} = Profile{{")
        for number, kelvin in enumerate((2856, 6504), 1):
            values = np.mean([colour_matrix(c, observer, patches, kelvin) for c in cameras], axis=0)
            row = ", ".join(f"{value:.8f}" for value in values.flat)
            print(f"    .matrix{number} = .{{ {row} }},")
        if model is None:
            print('    .model = "All sensors",')
        if name in ("a7iv", "r6_donor"):
            print(f'    .model = "{model}",')
            for number, key in enumerate(("A", "D65"), 1):
                values = forward_matrix(sensors[model], observer, patches, lights[key], lights["D50"])
                row = ", ".join(f"{value:.8f}" for value in values.flat)
                print(f"    .forward{number} = .{{ {row} }},")
        print("    .illuminant1 = 17,\n    .illuminant2 = 21,\n};")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data", type=Path, help="rawtoaces-data/data directory")
    generate(parser.parse_args().data)
