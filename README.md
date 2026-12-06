<p align="center"><img src="docs/readme-icon.png?v=5" alt="Listen Later icon" width="96"></p>

# Listen Later

Share a YouTube video to your podcast app. Listen Later is an Android companion
for a self-hosted [PigeonPod](https://github.com/aizhimou/pigeon-pod) server:
you share a video to it, the server's built-in Individual Videos feed picks
it up, and your podcast app plays it like any episode.

Inspired by the original Listenbox app, which shut down in 2025. Not affiliated with Listenbox, PigeonPod or YouTube.

## How it works

1. Sign in with your server address and login. You'll need to sign in again
   when your session expires.
2. Share a YouTube video to Listen Later, from YouTube or any app sharing
   its link (individual videos, not whole playlists). One tap, nothing
   opens. If you're signed out or offline, the video is saved and sends
   when it can.
3. The video shows up in your Individual Videos feed. The app's main screen
   has a Copy feed link button for subscribing to that feed in your podcast
   app.

The app never changes feed settings; quality, retention, and the rest stay
where you set them on your server's website.

## Install

Grab the APK from the [download page](https://mtndaleredneck.github.io/Listen-Later/)
and install it. You need a self-hosted PigeonPod server you can sign in to, and any
podcast app that can subscribe to an RSS feed.

Setup, privacy (including what the update check sends), and screenshots are
in [docs/details.md](docs/details.md).

## PigeonPod Feed cover art
This is a cover picture you can use for the PigeonPod feed that Listen Later sends your videos to. PigeonPod calls that feed "Individual Videos" by default.

[Download the cover art](https://mtndaleredneck.github.io/Listen-Later/podcast-cover-3000.png)

1. Download the cover art from the link above.
2. Open PigeonPod in your browser and sign in.
3. On the home page, click the Individual Videos feed (or the name you gave it).
4. At the top, click the pencil icon ("Edit title and cover") next to the feed's name. A box called "Customize Feed Info" opens.
5. Under "Custom Cover", click "Upload Image" and choose the picture you saved.
6. Click "Confirm".

Your podcast app shows the new cover the next time it refreshes the feed. Depending on the app, it might take a few days. Pocket Casts can take nearly a week to register the change.