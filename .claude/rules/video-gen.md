---
paths:
  - "lib/video_gen.rb"
  - "lib/agent/tools/video_gen.rb"
  - "lib/task_handlers/video_gen_handler.rb"
---

# Video generation

- Authorize the requested input mode before enqueue. `text` uses the brief alone, `image` needs exactly one still, and `reference` needs at least one selected still or clip. Missing sources stop the job before provider submission.
- Resolve Telegram file IDs from the current chat and confirmed forum topic. Keep file IDs and authenticated Telegram download URLs out of model context. Download source clips in the worker and upload their bytes to Atlas.
- Acquire the SQLite writer lock before checking the per-chat video quota and inserting the request. Use the originating message alone for a single video and include the authorized output span for distinct variants. Replays return the receipt for the same output. A legacy single-video origin cannot also create a variant batch.
- Persist the submit checkpoint before the paid Atlas request and the delivery receipt before writing the chat row. An ambiguous submit or send must never cause a duplicate. Persist a delivered video's Telegram file ID for future replies and history lookup.
- **Video references differ by model.** Wan 3.0 gets temporary Atlas URLs for stills and clips. Read the upload URL from `data.download_url` and accept the older `url` response. Use `image` for the first frame or typed `refers` entries for reference mode. Seedance 2.5 Flash still takes inline Base64 images and uploaded video URLs. Keep the authorized model in job params. Jobs queued before model selection must still use Seedance. A failed reference upload stops the job before the paid submit.
- Video authorization checks the request and source metadata with extended thinking disabled. If it times out, later proposals in the same agent turn cannot run the check again. A new user request gets a fresh check.
