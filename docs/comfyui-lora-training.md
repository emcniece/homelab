# Training a person LoRA in ComfyUI

Teaches Z-Image what a consenting adult looks like, for making thumbnails of
them. It uses ComfyUI's built-in training nodes on **k3s-07** (pve4's Radeon
8060S).

**Status (2026-12-21):** image generation is tested (Z-Image Turbo, 1024x1024,
8 steps: 18 s warm, 26 s cold). **Training is not tested on this GPU yet.** The
steps come from reading the node code in ComfyUI v0.49.0. Run the 10-step trial
in step 5 first.

## Environment

ComfyUI is a temporary, hand-made pod: `comfyui` in the `comfyui-test`
namespace. It isn't in Argo and its manifest isn't in this repo.

| What | Where |
|---|---|
| Files on k3s-07 | `/var/lib/ollama/comfyui-test` (Ollama's models disk) |
| Same files in the pod | `/data` |
| Training photos | `/data/ComfyUI/input/<name>` |
| Trained LoRAs | `/data/ComfyUI/output/loras` (also searched when loading LoRAs) |

The pod only runs `sleep`, so ComfyUI has to be started by hand if the
container restarts:

```sh
kubectl -n comfyui-test exec comfyui -- sh -c 'cd /data/ComfyUI && nohup /data/venv/bin/python main.py --listen 127.0.0.1 --port 8188 --bf16-vae --disable-mmap > /data/comfy.log 2>&1 </dev/null & echo $! > /data/comfy.pid'
```

## Before you start

- The person has agreed to the training and to how the results will be used.
  Agree on who can use the model, and delete it if they change their mind.
- Don't commit the photos, captions or LoRA to this repo.

## 1. Make ComfyUI private

ComfyUI has no login, and photos in its input folder can be viewed by anyone
who can open the page. Remove the LAN address, if it exists:

```sh
kubectl -n comfyui-test delete ingress comfyui --ignore-not-found
kubectl -n comfyui-test port-forward pod/comfyui 8188:8188
```

Leave the port-forward running and use <http://localhost:8188>. Run the other
commands in a second terminal.

## 2. Prepare the photos

Collect 20-30 sharp photos with only that person in the frame:

- About half close-up faces, a third waist-up, the rest full-body.
- Varied angles, lighting, clothes and backgrounds. Anything that repeats is
  learned as part of the person.
- For thumbnails, plenty of big expressions: shocked, laughing, pointing,
  thinking.
- No filters, sunglasses, blur or near-duplicates.
- From video: sharp still frames, a few seconds apart.

Put them in `~/lora/mychar01`. Crop each one **square** around the person and
export it as JPG (HEIC won't load). Next to each, add a caption file with the
same name:

```text
01.jpg
01.txt  ->  photo of mychar01, surprised expression, blue hoodie, plain wall
```

`mychar01` is the trigger word. Describe what should stay changeable (clothes,
expression, background). Leave out permanent features such as face shape.

## 3. Upload and resize

The loader doesn't resize or rotate photos, and it silently uses an empty
caption if the `.txt` is missing. This makes every photo 1024x1024 and reports
missing captions:

```sh
kubectl cp ~/lora/mychar01 comfyui-test/comfyui:/data/ComfyUI/input/mychar01
kubectl -n comfyui-test exec -i comfyui -- /data/venv/bin/python - <<'E'
from pathlib import Path
from PIL import Image, ImageOps
for p in sorted(Path("/data/ComfyUI/input/mychar01").iterdir()):
    if p.suffix.lower() in (".jpg", ".jpeg", ".png", ".webp"):
        im = ImageOps.exif_transpose(Image.open(p)).convert("RGB")
        ImageOps.fit(im, (1024, 1024)).save(p, quality=95)
        print(p.name, "ok" if p.with_suffix(".txt").exists() else "MISSING CAPTION")
E
```

## 4. Download the trainable model (12.3 GB, once)

Train on the full Z-Image model, which is meant for LoRA training. Generate
with the faster Turbo version, which is already installed.

```sh
kubectl -n comfyui-test exec comfyui -- sh -c 'cd /data/ComfyUI/models/diffusion_models && curl -fL -C - -O https://huggingface.co/Comfy-Org/z_image/resolve/main/split_files/diffusion_models/z_image_bf16.safetensors && echo "996a67d3ff666946b1c25cbc16d1b1918b6cc0ac166309e23fe3b3d830263dee  z_image_bf16.safetensors" | sha256sum -c -'
```

## 5. Train

Refresh the page, start a blank workflow, and double-click the canvas to add
each node:

| Node | Settings and connections |
|---|---|
| Load Diffusion Model | `z_image_bf16` -> Train LoRA `model` |
| Load CLIP | `qwen_3_4b`, type `lumina2` -> Make Training Dataset `clip` |
| Load VAE | `ae` -> Make Training Dataset `vae` |
| Load Image-Text (from Folder) | `mychar01`; `images` and `texts` -> Make Training Dataset |
| Make Training Dataset | `latents` -> Train LoRA `latents`, `conditioning` -> Train LoRA `positive` |
| Train LoRA | batch 1, learning rate `0.0001`, rank `16`, AdamW, bf16, gradient checkpointing on |
| Save LoRA Weights | connect `lora` and `steps`; prefix `loras/mychar01` |
| Plot Loss Graph | connect `loss_map` |

1. **Trial:** set `steps` to **10** and run it. Check for errors and note the
   seconds per step.
2. **Real run:** set `steps` to **500**, with `existing_lora` at `[None]`.
3. **Continue:** refresh, pick the newest file under `existing_lora`, and run
   another 500. Repeat to about 2,000 in total. Keep the file names: the step
   count is read from them.

Don't use Ollama while it trains, because they share the GPU and its memory.
Errors are in the log:
`kubectl -n comfyui-test exec comfyui -- tail -50 /data/comfy.log`

## 6. Make thumbnails

1. Open a Z-Image **Turbo** text-to-image template and set the size to
   **1280x720**.
2. Add **Load LoRA** (the model-only node, `LoraLoaderModelOnly`) right after
   the model loader. Start at strength `0.8`.
3. Use the trigger word in the prompt: `photo of mychar01, shocked expression,
   pointing left, bright yellow background, empty space on the right`
4. Compare the 500-step versions using the same seed.

| Problem | Try |
|---|---|
| Doesn't look like them | Train longer, or raise the strength |
| Every image copies the training photos | An earlier version, or lower strength |
| Same clothes or background every time | More varied photos, with those things captioned |

Add title text in an image editor. For realistic scenes that didn't happen,
check YouTube's rules on disclosing altered content.

## 7. Clean up

Once training is finished, delete the uploaded photos and captions:

```sh
kubectl -n comfyui-test exec comfyui -- rm -r /data/ComfyUI/input/mychar01
```

If the person withdraws consent, also delete the LoRA files
(`output/loras/mychar01*`), generated images of them in `output/`, and any
copies elsewhere.
