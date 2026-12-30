"""Render a branded, shareable 1080 x 1920 MP4 from an ÖKFB goal clip."""
import json
import math
import shutil
import signal
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor

from PIL import Image, ImageChops, ImageDraw, ImageFont, ImageOps

W, H = 1080, 1920
RED = '#F00032'
WHITE = '#FAFAFA'
MUTED = '#D4D4D8'
ASSETS = Path(__file__).parent
MAX_CLIP_SECONDS = 35
MAX_VIDEO_BYTES = 90 * 1024 * 1024
MAX_IMAGE_BYTES = 8 * 1024 * 1024
SAFE_HOSTS = {
    'oekfb-media.fra1.digitaloceanspaces.com',
    'oekfb-media.fra1.cdn.digitaloceanspaces.com',
    'firebasestorage.googleapis.com',
    'storage.googleapis.com',
}
Image.MAX_IMAGE_PIXELS = 8_000_000


def trusted_url(value):
    parsed = urllib.parse.urlsplit(value)
    if parsed.scheme != 'https' or parsed.hostname not in SAFE_HOSTS or parsed.username or parsed.password or parsed.port not in (None, 443):
        raise ValueError('Unsupported media URL')
    return value


class TrustedRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        trusted_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def download(url, destination, limit):
    opener = urllib.request.build_opener(TrustedRedirect())
    request = urllib.request.Request(trusted_url(url), headers={'User-Agent': 'OEKFB Goal Reel'})
    with opener.open(request, timeout=12) as response, destination.open('wb') as target:
        total = 0
        while chunk := response.read(64 * 1024):
            total += len(chunk)
            if total > limit:
                raise ValueError('Media is too large')
            target.write(chunk)
    if not total:
        raise ValueError('Empty media')


def load_image(url, directory, name):
    if not url:
        return None
    try:
        file = directory / name
        download(url, file, MAX_IMAGE_BYTES)
        with Image.open(file) as original:
            if original.width * original.height > Image.MAX_IMAGE_PIXELS:
                return None
            image = ImageOps.exif_transpose(original).convert('RGBA')
            image.thumbnail((720, 720), Image.Resampling.LANCZOS)
            return image
    except (OSError, ValueError, Image.DecompressionBombError):
        return None


def font(name, size):
    return ImageFont.truetype(str(ASSETS / f'Archivo-{name}.ttf'), size)


def fit_font(draw, text, width, name, size, minimum=24):
    while size > minimum and draw.textlength(text, font=font(name, size)) > width:
        size -= 2
    return font(name, size)


def draw_label(draw, position, text, width, face, size, minimum=24, **style):
    text = ' '.join(text.split())
    fitted = fit_font(draw, text, width, face, size, minimum)
    if draw.textlength(text, font=fitted) > width:
        low, high = 0, len(text)
        while low < high:
            mid = (low + high + 1) // 2
            if draw.textlength(text[:mid] + '…', font=fitted) <= width:
                low = mid
            else:
                high = mid - 1
        text = text[:low].rstrip() + '…'
    draw.text(position, text, font=fitted, **style)


def contain(canvas, image, box):
    if image is None:
        return
    x, y, width, height = box
    fitted = ImageOps.contain(image, (width, height), Image.Resampling.LANCZOS)
    canvas.alpha_composite(fitted, (x + (width - fitted.width) // 2, y + (height - fitted.height) // 2))


def crest(canvas, image, team, cx):
    draw = ImageDraw.Draw(canvas)
    x, y, size = cx - 67, 270, 134
    draw.rounded_rectangle((x, y, x + size, y + size), radius=20, fill=WHITE)
    if image:
        contain(canvas, image, (x + 10, y + 10, size - 20, size - 20))
    else:
        initials = ''.join(word[0] for word in team.split() if word)[:3].upper() or '–'
        draw.text((cx, y + size // 2), initials, font=fit_font(draw, initials, 105, 'Bold', 46), fill='#111114', anchor='mm')
    team = team.upper()
    draw_label(draw, (cx, 437), team, 295, 'Bold', 38, 21, fill=WHITE, anchor='mm', stroke_width=2, stroke_fill='#171719')


def name_lines(draw, name, width):
    words = name.upper().split()
    if not words:
        return []
    maximum = font('Display-ExtraBold', 70)
    lines = [' '.join(words)]
    if len(words) > 1 and draw.textlength(lines[0], font=maximum) > width:
        best = min(range(1, len(words)), key=lambda index: max(
            draw.textlength(' '.join(words[:index]), font=maximum),
            draw.textlength(' '.join(words[index:]), font=maximum)))
        lines = [' '.join(words[:best]), ' '.join(words[best:])]
    return lines


def draw_gradient(canvas, layout):
    # The source stays visible in the central band while the upper and lower graphics remain readable.
    layer = Image.new('RGBA', (1, H))
    for y in range(H):
        top = max(0.0, 1 - y / 570)
        bottom = max(0.0, (y - 1080) / 840)
        score_band = max(0.0, 1 - abs(y - 330) / 230)
        if layout == 'wide':
            alpha = int(max(top * 85, score_band * 62, bottom * 232))
        else:
            alpha = int(max(top * 110, score_band * 65, bottom * 235))
        layer.putpixel((0, y), (9, 9, 11, alpha))
    canvas.alpha_composite(layer.resize((W, H)))


def draw_net(canvas):
    artwork = Image.new('RGBA', (W, H))
    draw = ImageDraw.Draw(artwork)
    ink = (240, 0, 50, 42)
    a, b, c, d = (55, 1210), (548, 1210), (607, 1470), (104, 1470)
    draw.line([a, b, c, d, a], fill=ink, width=5)
    draw.line([(a[0], a[1]), (22, 1260), (104, 1470)], fill=ink, width=4)
    for i in range(1, 9):
        fraction = i / 9
        draw.line([(a[0] + (b[0] - a[0]) * fraction, a[1]), (d[0] + (c[0] - d[0]) * fraction, d[1])], fill=ink, width=2)
    for i in range(1, 5):
        fraction = i / 5
        draw.line([(a[0] + (d[0] - a[0]) * fraction, a[1] + (d[1] - a[1]) * fraction), (b[0] + (c[0] - b[0]) * fraction, b[1] + (c[1] - b[1]) * fraction)], fill=ink, width=2)
    canvas.alpha_composite(artwork)


def overlay(meta, images, score, changed):
    canvas = Image.new('RGBA', (W, H))
    draw_gradient(canvas, meta['layout'])
    draw_net(canvas)
    draw = ImageDraw.Draw(canvas)
    german = meta.get('language') == 'de'
    score_label = ('ENDSTAND' if german else 'FINAL SCORE') if meta.get('scoreIsFinal') else ('SPIELSTAND' if german else 'SCORE')
    draw.text((540, 233), score_label, font=font('Bold', 28), fill=MUTED, anchor='mm')
    crest(canvas, images['home'], meta['home']['name'], 190)
    crest(canvas, images['away'], meta['away']['name'], 890)
    draw = ImageDraw.Draw(canvas)
    before = meta.get('scoreBefore') or score
    left = str(score['home'])
    right = str(score['away'])
    draw.text((447, 340), left, font=fit_font(draw, left, 170, 'Black', 145), fill=RED if changed and score['home'] != before['home'] else WHITE, anchor='mm', stroke_width=2, stroke_fill='#171719')
    draw.text((540, 340), ':', font=font('Black', 85), fill=WHITE, anchor='mm', stroke_width=2, stroke_fill='#171719')
    draw.text((633, 340), right, font=fit_font(draw, right, 170, 'Black', 145), fill=RED if changed and score['away'] != before['away'] else WHITE, anchor='mm', stroke_width=2, stroke_fill='#171719')
    draw.rectangle((490, 419, 590, 426), fill=RED)

    # Mandatory federation mark, aligned with the Veo mark along the footage's lower edge.
    with Image.open(ASSETS / 'oekfb-white.png') as brand:
        contain(canvas, brand.convert('RGBA'), (45, 1082, 180, 66))

    # Put the scorer above Instagram's caption area, with the portrait to the right.
    portrait = images['player']
    if portrait:
        fitted = ImageOps.contain(portrait, (320, 420), Image.Resampling.LANCZOS)
        alpha = fitted.getchannel('A')
        fade = Image.new('L', (1, fitted.height))
        for y in range(fitted.height):
            fade.putpixel((0, y), int(255 * min(1, (fitted.height - y) / max(1, fitted.height * 0.17))))
        fitted.putalpha(ImageChops.multiply(alpha, fade.resize(fitted.size)))
        canvas.alpha_composite(fitted, (674 + (320 - fitted.width) // 2, 1190 + (420 - fitted.height) // 2))
    name_width = 590 if portrait else 920
    draw = ImageDraw.Draw(canvas)
    minute = meta.get('minute')
    if minute is not None:
        draw.rectangle((75, 1267, 85, 1320), fill=RED)
        draw.text((101, 1294), f'{minute}′', font=font('Bold', 56), fill=WHITE, anchor='lm')
    event = ('EIGENTOR' if german else 'OWN GOAL') if meta.get('ownGoal') else ('TOR!' if german else 'GOAL!')
    draw_label(draw, (70, 1394), event, name_width, 'Black', 162, 85, fill=RED, anchor='lm')
    lines = name_lines(draw, meta.get('playerName') or '', name_width)
    for i, line in enumerate(lines):
        draw_label(draw, (77, 1510 + i * 70), line, name_width, 'Display-ExtraBold', 68, 34, fill=WHITE, anchor='lm')
    team = meta.get('teamName') or ''
    if team:
        draw_label(draw, (79, 1510 + max(len(lines), 1) * 70 + 12), team, name_width, 'Regular', 32, fill=MUTED, anchor='lm')
    return canvas


def probe_duration(file):
    command = [shutil.which('ffprobe') or '/usr/bin/ffprobe', '-v', 'error', '-show_entries', 'format=duration', '-of', 'default=noprint_wrappers=1:nokey=1', str(file)]
    result = subprocess.run(command, check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=8)
    duration = float(result.stdout)
    if not math.isfinite(duration) or duration <= 0:
        raise ValueError('Invalid clip duration')
    return duration


def render(meta, directory, output, local_video=None, montage_bitrate=None):
    image_urls = {'home': meta['home'].get('logo'), 'away': meta['away'].get('logo'), 'player': meta.get('playerImage')}
    with ThreadPoolExecutor(max_workers=3) as executor:
        futures = {name: executor.submit(load_image, url, directory, f'{name}.img') for name, url in image_urls.items()}
        images = {name: future.result() for name, future in futures.items()}
    seek = 0.0
    offset = meta.get('goalOffset')
    source = None
    if local_video:
        source = Path(local_video)
        available = probe_duration(source)
    elif meta.get('clipURL') and meta.get('clipURL') != meta.get('recordingURL'):
        candidate = directory / 'source.mp4'
        try:
            download(meta['clipURL'], candidate, MAX_VIDEO_BYTES)
            available = probe_duration(candidate)
            source = candidate
        except (OSError, ValueError, subprocess.SubprocessError):
            # A stale or oversized individual clip can still be exported from its original recording.
            if not meta.get('recordingURL') or not meta.get('duration', 0) > 0:
                raise
            candidate.unlink(missing_ok=True)
    if source is not None:
        declared = float(meta.get('duration') or 0)
        absolute_start = max(0, float(meta.get('startSecond') or 0))
        # Stored clips are usually cut files. Some older entries point to the recording itself.
        seek = absolute_start if declared > 0 and available > declared + 5 and absolute_start + declared <= available + 1 else 0.0
        duration = min(available - seek, declared if declared > 0 else available)
        source = str(source)
        input_options = ['-protocol_whitelist', 'file,crypto']
    else:
        source = trusted_url(meta['recordingURL'])
        seek = max(0, float(meta['startSecond']))
        duration = float(meta['duration'])
        input_options = ['-rw_timeout', '15000000', '-protocol_whitelist', 'https,tls,tcp,crypto']
    # Keep a montage concise, with the approach and celebration of every recorded goal.
    if montage_bitrate is not None:
        goal = float(offset) if offset is not None and 0 <= offset < duration else max(0, duration - 2)
        clip_start = max(0, goal - 6)
        clip_end = min(duration, goal + 4)
        seek += clip_start
        offset = goal - clip_start
        duration = clip_end - clip_start
    elif duration > MAX_CLIP_SECONDS:
        clip_start = max(0, min((offset or 0) - 25, duration - MAX_CLIP_SECONDS))
        seek += clip_start
        if offset is not None:
            offset -= clip_start
        duration = MAX_CLIP_SECONDS
    if seek:
        input_options += ['-ss', str(seek)]
    if duration < 0.5:
        raise ValueError('Clip is too short')

    after = meta['scoreAfter']
    before = meta.get('scoreBefore')
    change = None
    if before and before != after:
        change = float(offset) if offset is not None and 0 < offset < duration else max(0, duration - 2)
    first_overlay = directory / 'score-before.png'
    last_overlay = directory / 'score-after.png'
    overlay(meta, images, before if change is not None else after, False).save(first_overlay)
    if change is not None:
        overlay(meta, images, after, True).save(last_overlay)

    ffmpeg = shutil.which('ffmpeg') or '/usr/bin/ffmpeg'
    command = [ffmpeg, '-hide_banner', '-loglevel', 'error', '-nostdin', '-y', *input_options, '-i', source,
               '-loop', '1', '-framerate', '24', '-i', str(first_overlay)]
    if change is not None:
        command += ['-loop', '1', '-framerate', '24', '-i', str(last_overlay)]
    if meta['layout'] == 'wide':
        graph = ('[0:v]fps=24,setsar=1,split=2[wide][fill];'
                 '[fill]scale=270:480:force_original_aspect_ratio=increase,crop=270:480,gblur=sigma=12,eq=brightness=-0.03:saturation=0.85,scale=1080:1920:flags=fast_bilinear[back];'
                 '[wide]scale=1080:800:force_original_aspect_ratio=decrease:force_divisible_by=2[front];'
                 '[back][front]overlay=(W-w)/2:(H-h)/2-100:shortest=1[base]')
    else:
        crop_fraction = min(100, max(0, int(meta.get('cropPosition', 50)))) / 100
        graph = f'[0:v]fps=24,setsar=1,scale=1080:1920:force_original_aspect_ratio=increase:force_divisible_by=2,crop=1080:1920:(iw-ow)*{crop_fraction:.2f}:(ih-oh)/2[base]'
    if change is None:
        graph += ';[base][1:v]overlay=0:0:shortest=1[out]'
    else:
        graph += f";[base][1:v]overlay=0:0:shortest=1:enable='lt(t,{change:.3f})'[prior];[prior][2:v]overlay=0:0:shortest=1:enable='gte(t,{change:.3f})'[out]"
    audio_map = '0:a?'
    if montage_bitrate is not None:
        probe = [shutil.which('ffprobe') or '/usr/bin/ffprobe', '-v', 'error', '-select_streams', 'a:0', '-show_entries', 'stream=index', '-of', 'csv=p=0', source]
        has_audio = bool(subprocess.run(probe, capture_output=True, timeout=15, check=True).stdout.strip())
        if not has_audio:
            audio_index = 3 if change is not None else 2
            command += ['-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo']
            audio_map = f'{audio_index}:a'
        else:
            audio_map = '0:a:0'
    command += ['-filter_complex_threads', '1', '-filter_complex', graph, '-map', '[out]', '-map', audio_map, '-t', f'{duration:.3f}',
                '-c:v', 'libx264', '-preset', 'ultrafast', '-threads', '1', '-pix_fmt', 'yuv420p']
    if montage_bitrate is None:
        command += ['-crf', '23', '-maxrate', '7M', '-bufsize', '14M']
    else:
        command += ['-b:v', f'{montage_bitrate}k', '-maxrate', f'{montage_bitrate}k', '-bufsize', f'{montage_bitrate * 2}k', '-g', '48', '-af', 'apad', '-ar', '48000', '-ac', '2']
    command += ['-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', str(output)]
    subprocess.run(command, check=True, stderr=subprocess.DEVNULL, timeout=150)


def render_montage(clips, directory, output, local_video=None):
    if not clips:
        raise ValueError('No goal highlights')
    # 10 seconds per available goal, with room for audio and container overhead.
    bitrate = max(100, min(2400, int(38 * 1024 * 1024 * 8 / (10 * len(clips) * 1000)) - 128))
    parts = []
    for index, metadata in enumerate(clips):
        part_directory = directory / f'part-{index}'
        part_directory.mkdir()
        part = part_directory / 'goal.mp4'
        render(metadata, part_directory, part, local_video=local_video, montage_bitrate=bitrate)
        parts.append(part)
        # Keep only the rendered segment, reducing disk use for longer matches.
        for item in part_directory.iterdir():
            if item != part:
                item.unlink()
    playlist = directory / 'parts.txt'
    playlist.write_text(''.join(f"file 'part-{index}/goal.mp4'\n" for index in range(len(parts))))
    ffmpeg = shutil.which('ffmpeg') or '/usr/bin/ffmpeg'
    subprocess.run([ffmpeg, '-hide_banner', '-loglevel', 'error', '-nostdin', '-y', '-f', 'concat', '-safe', '1', '-i', str(playlist), '-c', 'copy', '-movflags', '+faststart', str(output)], check=True, stderr=subprocess.DEVNULL, timeout=60)


def main():
    metadata_path, output_path = Path(sys.argv[1]), Path(sys.argv[2])
    metadata = json.loads(metadata_path.read_text())
    if 'clips' in metadata:
        render_montage(metadata['clips'], metadata_path.parent, output_path)
    else:
        render(metadata, metadata_path.parent, output_path)


def cancel_render(_signum, _frame):
    raise TimeoutError('Reel rendering cancelled')


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, cancel_render)
    try:
        main()
    except Exception as error:
        # Never output signed media URLs or user metadata to server logs.
        print(type(error).__name__, file=sys.stderr)
        sys.exit(1)
