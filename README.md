# Roll Credits

Who filmed this part? What song plays in it? Give Roll Credits a YouTube URL. It reads the credits and music listings, then shows each finding beside the frame or source passage that supports it. Built for [Skate Video Site](https://skatevideosite.com) during [Fly.io Hacksgiving](https://fly.io/hacksgiving/).

## What you get

[Watch the 37-second demo: finding the credits in Bobby Worrest’s STYX part](https://svs-roll-credits-demo.t3.tigrisbucket.io/hacksgiving-2026/roll-credits.mp4)

![The form and CLI call RollCredits.research on one Sprite. It reads the upload, scans available footage, searches Exa, saves private evidence, and returns the result.](research-flow.svg)

On Bobby Worrest’s [STYX part](https://youtu.be/bhs6vy_O82U), the reader found a filming and editing card at **3:46** and a music card at **3:51**. Open a reading to inspect its frame. A printed song credit is not an audio match.

- **Sprite:** The Ruby app fetches upload details with `yt-dlp`. FFmpeg extracts frames and Tesseract reads their text.
- **Exa connector:** Searches for other pages about the same video. A credit gets a source link only if the excerpt supports the same role and name, or song and artist. The search does not send private frames or their text to Exa.
- **Tigris connector:** Stores the result and cited frames in a private bucket. When you expand a reading, the app checks the stored image against its recorded hash before serving it.

The form and CLI call the same Ruby module. Both return the [JSON contract](response.schema.json). The app proposes credits for review; it does not write catalog records.

```ruby
require_relative "lib/roll_credits/roll_credits"

result = RollCredits.research(youtube_url)
```

Optional: install a vision model in Ollama on the Sprite and set `ARCHAEOLOGIST_LLM_MODEL` to its ID. RubyLLM sends up to four cited frames to the local model for a second reading. The model sees the image, not the first reading. If it fails, the original reading stays available.

## Install on a Fly Sprite

Clone this repository. Install the [Sprite CLI](https://sprites.dev/) and sign in. From the clone, set `ORG` and `SPRITE` to your Fly organization and Sprite names. Copy the committed source to a new directory on the Sprite:

```sh
sprite exec -o "$ORG" -s "$SPRITE" -- mkdir roll-credits
git archive HEAD | sprite exec -o "$ORG" -s "$SPRITE" --dir roll-credits --stdin -- tar -xf -
sprite console -o "$ORG" -s "$SPRITE" --no-port-forward
```

Use Ruby 3.4 or newer with Bundler. Install FFmpeg, English Tesseract, and a current `yt-dlp` executable on the Sprite. On Ubuntu with Ruby and `yt-dlp` already on the path:

```sh
cd ~/roll-credits
sudo apt-get update
sudo apt-get install -y ffmpeg tesseract-ocr tesseract-ocr-eng
bundle install
yt-dlp --version
```

## Connect Exa and private Tigris storage

1. In **Fly → Sprites → Connectors**, configure an [Exa connector](https://fly.io/sprites/ecosystem/) and authorize your Sprite. The app uses `/search`. Store the Exa key in the connector, not on the Sprite.
2. Create a **private** Tigris bucket. Configure a [Tigris connector](https://fly.io/sprites/ecosystem/#connectors/tigris) with read and write access to that bucket. Authorize your Sprite. The gateway signs storage requests; the app does not need bucket keys.
3. Set the two gateway base URLs and the bucket name in `~/.roll-credits.env` on the Sprite. Do not add this file to the distribution. The browser receives neither gateway URLs nor public storage links.

   ```sh
   export EXA_CONNECTOR_BASE_URL='https://api.sprites.dev/v1/gateway/exa/CONNECTOR_ID'
   export TIGRIS_CONNECTOR_BASE_URL='https://api.sprites.dev/v1/gateway/tigris/CONNECTOR_ID'
   export RESEARCH_EVIDENCE_BUCKET='PRIVATE_BUCKET'
   ```

## Run one investigation

From the distribution root on the Sprite:

```sh
. ~/.roll-credits.env
bundle exec ruby serve.rb
```

The server listens on loopback only (`127.0.0.1:8176`; set `PORT` to change the port). Do not expose it through a public proxy. From a second shell on the **same Sprite**, submit a URL for footage you may process:

```sh
curl --json '{"url":"https://www.youtube.com/watch?v=VIDEO_ID_11"}' \
  http://127.0.0.1:8176/research
```

`POST /research` accepts one JSON field, `url`. Replace `VIDEO_ID_11` with the actual 11-character video ID. The request waits for the run and returns JSON. A second active request receives HTTP 429. Exa queries and object storage can incur charges.

In the response, `frames: null` means the scan did not finish. An empty array means it finished but found no credit candidates. Each cited `frame` points to an entry in `evidence` with a private object key and its SHA-256 hash. `evidence_key` identifies the saved JSON. Per-credit `web_evidence` holds supporting passages; `web_search.sources` also includes leads that did not confirm a credit.

To use the same connected pipeline without starting the server, run:

```sh
bundle exec ruby cli.rb 'https://youtu.be/VIDEO_ID_11'
```

Metadata lookup requires YouTube access even when you supply local footage. If downloading is restricted, pass `--video /private/path/to/matching.mp4` to the CLI for a copy you have permission to use. Do not add that file or private evidence to the distribution.

For the browser form, set `CONTEST_MEDIA_DIR` to a private directory on the Sprite before starting the server. Name each original video `YOUTUBE_ID.mp4`. The service still fetches the upload metadata and runs OCR on each submission. It does not reuse a previous result. Without a matching file, it attempts a download of a non-live video up to ten minutes and 180 MB.

To open the form on your own workstation, run `sprite proxy -o "$ORG" -s "$SPRITE" 8176:8176` and open `http://127.0.0.1:8176/` there. Keep the ports the same. No background queue is required: each POST performs one run on the Sprite. This local operator tool has no public user accounts or catalog write access.

Run `bundle exec ruby -e 'Dir["test/*_test.rb"].sort.each { |f| require_relative f }'` from the distribution root. These tests do not spend Exa or storage credits. To test the live services, submit a URL, check `web_search.status`, then expand a frame in the form. The server reads the saved JSON and checks the PNG against its SHA-256 before sending it to the browser. Each evidence object must fit in one gateway read (8 MiB). Never make the bucket public to test a link.
