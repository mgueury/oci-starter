#!/usr/bin/env python3
"""Local, standard-library-only catalog facts, validation and ownership-aware updates.

No profiles, database connections, provisioning or Git writes are performed.
"""
import argparse
import base64
from contextlib import contextmanager
from datetime import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import zlib
import subprocess
import tempfile

ASSET_LIMIT = 5 * 1024 * 1024
HISTORY_LIMIT = 1_000_000
FIELDS = {'format_version', 'app_name', 'display_name', 'description', 'demo_instructions',
          'generated_description', 'created_at', 'tags', 'architecture_file', 'history_file', 'diagrams', 'screenshot'}
DEFAULTS = dict(format_version=1, display_name='', description='', generated_description='', demo_instructions='',
                created_at=None, tags=[], architecture_file='architecture.md',
                history_file=None, diagrams=[], screenshot=None)


def digest(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False, sort_keys=True,
                                     separators=(',', ':')).encode()).hexdigest()


def safe_root(value):
    root = Path(os.path.abspath(value))
    if any(p.is_symlink() for p in (root, *root.parents)) or not root.is_dir():
        raise ValueError('Select an existing project directory without symlinks.')
    if not re.fullmatch(r'[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?', root.name):
        raise ValueError('Project directory must be a lowercase catalog application name, at most 63 characters.')
    return root


def check_tree(directory):
    if any(p.is_symlink() for p in (directory, *directory.parents)):
        raise ValueError('Metadata paths must not contain symlinks.')
    if not directory.is_dir():
        raise ValueError('Metadata directory does not exist.')
    for p in directory.rglob('*'):
        if p.is_symlink() or not (p.is_dir() or stat.S_ISREG(p.lstat().st_mode)):
            raise ValueError('Metadata must contain only regular files and directories.')


def asset(directory, relative):
    if not isinstance(relative, str) or not relative or Path(relative).is_absolute() or '..' in Path(relative).parts:
        raise ValueError('Asset paths must be relative and stay inside metadata/.')
    p = directory / relative
    if any(x.is_symlink() for x in (p, *p.parents)) or not p.is_file():
        raise ValueError('Metadata asset is missing or uses a symlink.')
    if p.stat().st_size > ASSET_LIMIT:
        raise ValueError('Each metadata asset must be at most 5 MiB.')
    return p.read_bytes()


def text(value, label, limit):
    if not isinstance(value, str) or len(value) > limit:
        raise ValueError(f'{label} must be text, at most {limit} characters.')
    return value


def image(data):
    # Container integrity without executing an image decoder or requiring Pillow.
    if data.startswith(b'\x89PNG\r\n\x1a\n'):
        offset, header, end = 8, False, False
        while offset + 12 <= len(data):
            length = struct.unpack('>I', data[offset:offset+4])[0]
            kind = data[offset+4:offset+8]
            payload = data[offset+8:offset+8+length]
            crc = data[offset+8+length:offset+12+length]
            if len(crc) != 4 or zlib.crc32(kind+payload) != struct.unpack('>I', crc)[0]:
                raise ValueError('Invalid PNG asset.')
            if offset == 8:
                if kind != b'IHDR' or length != 13: raise ValueError('Invalid PNG header.')
                width, height = struct.unpack('>II', payload[:8])
                if not width or not height or width*height > 25_000_000: raise ValueError('Invalid or oversized image dimensions.')
                header = True
            offset += length + 12
            if kind == b'IEND':
                end = True; break
        if not header or not end: raise ValueError('Incomplete PNG asset.')
    elif data.startswith(b'\xff\xd8\xff'):
        if not data.endswith(b'\xff\xd9') or len(data)<20: raise ValueError('Incomplete JPEG asset.')
    elif data.startswith(b'RIFF') and data[8:12] == b'WEBP':
        if len(data)<20 or int.from_bytes(data[4:8], 'little')+8 != len(data): raise ValueError('Invalid WebP asset.')
    else:
        raise ValueError('Images must be PNG, JPEG or WebP.')


def load(directory, app, partial=False):
    check_tree(directory)
    m = json.loads(asset(directory, 'metadata.json'))
    if not isinstance(m, dict) or set(m) - FIELDS or m.get('format_version') != 1 or m.get('app_name') != app:
        raise ValueError('Unsupported manifest fields/version or app_name differs from project directory.')
    m = {**DEFAULTS, **m}
    if not text(m['display_name'], 'Display name', 120).strip():
        if not partial:
            raise ValueError('Display name is required.')
    text(m['description'], 'Description', 2000)
    text(m['generated_description'], 'Generated description', 2000)
    text(m['demo_instructions'], 'Demo instructions', 2000)
    if m['created_at'] is not None:
        date = datetime.fromisoformat(m['created_at'].replace('Z', '+00:00'))
        if date.tzinfo is None:
            raise ValueError('Creation date must have a timezone.')
    if not isinstance(m['tags'], list) or len(m['tags']) > 50:
        raise ValueError('At most 50 tags are allowed.')
    for tag in m['tags']:
        if not text(tag, 'Tag', 80).strip() or len(tag.strip().casefold()) > 80 or any(ord(c)<32 for c in tag):
            raise ValueError('Tags must not be empty.')
    def prose(key, fallback, limit):
        relative = m.get(key, fallback)
        if relative is None:
            return ''
        if partial and not (directory / relative).exists():
            # Still reject path escapes even for an incomplete first generation.
            if not isinstance(relative, str) or Path(relative).is_absolute() or '..' in Path(relative).parts:
                raise ValueError('Unsafe asset path.')
            return ''
        return text(asset(directory, relative).decode(), key, limit)
    architecture = prose('architecture_file', 'architecture.md', 100000)
    history = prose('history_file', None, HISTORY_LIMIT)
    if not isinstance(m['diagrams'], list) or len(m['diagrams']) > 20:
        raise ValueError('At most 20 diagrams are allowed.')
    diagrams, total = [], 0
    for d in m['diagrams']:
        if not isinstance(d, dict) or set(d) - {'kind', 'caption', 'file'} or d.get('kind') not in ('mermaid', 'image'):
            raise ValueError('Invalid diagram descriptor.')
        text(d.get('caption', ''), 'Caption', 500)
        data = asset(directory, d.get('file'))
        if d['kind'] == 'mermaid':
            if not text(data.decode(), 'Mermaid', 100000).strip():
                raise ValueError('Mermaid must not be empty.')
        else:
            image(data)
            total += len(data)
        diagrams.append((d, data))
    if total > 25 * 1024 * 1024:
        raise ValueError('Combined diagram images must be at most 25 MiB.')
    if m['screenshot']:
        image(asset(directory, m['screenshot']))
    return m, architecture, history, diagrams


def prefix_check(root):
    # Structural literal parsing only. Never source shell profiles/settings.
    path = root / 'terraform.tfvars'
    if path.is_symlink():
        raise ValueError('Project configuration must not be a symlink.')
    if not path.is_file():
        return
    matches = re.findall(r'^\s*(?:export\s+)?(?:TF_VAR_)?prefix\s*=\s*[\"\']([^\"\'\n]+)[\"\']', path.read_text(), re.M)
    if matches and matches[-1] != root.name:
        raise ValueError('Application identity conflict: project directory and configured deployment prefix differ. '
                         'Ask the user to resolve the directory/prefix/app_name; no identity was changed.')


def git(root, *args, check=True):
    result = subprocess.run(['git', '-C', str(root), *args], capture_output=True, check=False)
    if check and result.returncode:
        raise ValueError('Git history could not be read; no metadata was changed.')
    return result


def project_files(paths):
    # Metadata, generated build products and secrets are not application history evidence.
    return [p for p in paths if p and p.split('/')[0] not in
            {'metadata', '.git'}]


def redact(value):
    value = re.sub(r'-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----.*', '[private key redacted]', value, flags=re.I|re.S)
    return re.sub(r'(?i)((?:[A-Z_]*password|auth_token|client_secret)\s*[=:]\s*)([\"\']?)([^\s\"\']+)',
                  lambda m: m[1] + m[2] + '[redacted]', value)


def markdown(value):
    # One logical line; keep arbitrary Git content inert in Markdown.
    return re.sub(r'[\x00-\x1f\x7f]', ' ', value).replace('`', "'").replace('<', '&lt;').replace('>', '&gt;')


def facts(root):
    prefix_check(root)
    files = []
    for base, dirs, names in os.walk(root, followlinks=False):
        dirs[:] = sorted(d for d in dirs if d not in {'.git', 'metadata', 'target', '.terraform', '.venv',
                        'node_modules', '__pycache__'} and not (Path(base)/d).is_symlink())
        for n in sorted(names):
            p = Path(base)/n
            if p.is_symlink() or not p.is_file():
                continue
            # Paths only: never dump configuration, credentials or source into fact logs.
            if re.search(r'(?:\.env|secret|credential|private|password|\.pem$|\.key$|tfstate)', n, re.I):
                continue
            files.append(str(p.relative_to(root)))
    out = {'app_name': root.name, 'files': files, 'commits': [], 'uncommitted_files': []}
    try:
        probe = git(root, 'rev-parse', '--show-toplevel', check=False)
    except FileNotFoundError:
        probe = None
    if probe is None or probe.returncode:
        out.update(git_available=False, history='# Project history\n\nGit history is unavailable for this project.\n')
        return out
    top = Path(os.fsdecode(probe.stdout).strip()).resolve()
    scope = root.relative_to(top).as_posix()
    scope = '' if scope == '.' else scope + '/'
    # --full-history and per-parent file unions retain merge commits affecting this project.
    head = git(root, 'rev-parse', '--verify', 'HEAD', check=False)
    commits = git(root, 'rev-list', '--topo-order', 'HEAD').stdout.decode().splitlines() if head.returncode == 0 else []
    def scoped(raw):
        paths = [os.fsdecode(p) for p in raw.split(b'\0') if p]
        return project_files([p[len(scope):] for p in paths if p.startswith(scope)])
    for commit in commits:
        paths = scoped(git(root, 'diff-tree', '--root', '-m', '--no-commit-id', '--name-only', '-r', '-z', commit).stdout)
        if not paths:
            continue
        details = git(root, 'show', '-s', '--format=%cn%x00%cI%x00%s', commit).stdout.decode(errors='replace').rstrip('\n').split('\0', 2)
        committer, date, subject = details
        subject = redact(subject)
        paths = sorted(set(paths))
        uninformative = re.fullmatch(r'(?:update|updates|fix|fixes|change|changes|wip|commit|test|misc|\.+|initial)(?:[ .!\d]*)', subject.strip(), re.I)
        summary = subject if subject.strip() and not uninformative else 'Updated ' + ', '.join(paths)
        if uninformative or not subject.strip():
            stats = git(root, 'diff-tree', '--root', '-m', '--no-commit-id', '--numstat', '-r', commit).stdout.decode(errors='replace').splitlines()
            added = removed = 0
            for line in stats:
                parts = line.split('\t', 2)
                if len(parts) == 3 and parts[2].startswith(scope) and parts[2][len(scope):] in paths:
                    added += int(parts[0]) if parts[0].isdigit() else 0
                    removed += int(parts[1]) if parts[1].isdigit() else 0
            summary += f' ({added} lines added, {removed} removed)'
        out['commits'].append({'hash': commit, 'committer': committer, 'date': date,
                               'summary': summary, 'files': paths})
    # Timestamp order is newest-first; hashes break ties deterministically.
    out['commits'].sort(key=lambda c: (datetime.fromisoformat(c['date']).timestamp(), c['hash']), reverse=True)
    status = git(root, 'status', '--porcelain=v1', '-z', '--untracked-files=all', '--', str(root)).stdout.split(b'\0')
    changed, i = [], 0
    while i < len(status):
        row = status[i]
        i += 1
        if not row:
            continue
        # porcelain paths are relative to repository root, including when -C is a child.
        path = os.fsdecode(row[3:])
        if path.startswith(scope):
            changed.extend(project_files([path[len(scope):]]))
        if row[:1] in (b'R', b'C') or row[1:2] in (b'R', b'C'):
            if i < len(status):
                old = os.fsdecode(status[i]); i += 1
                if old.startswith(scope): changed.extend(project_files([old[len(scope):]]))
    out['uncommitted_files'] = sorted(set(changed))
    lines = ['# Project history', '']
    if changed:
        lines += ['## Uncommitted changes', '', 'These local changes are not committed; committer and commit date are unavailable.', '']
        lines += ['- ' + markdown(p) for p in sorted(set(changed))]
        lines += ['']
    for c in out['commits']:
        lines += ['## ' + c['date'], '', '- Committer: ' + markdown(c['committer']),
                  '- Commit: `' + c['hash'] + '`', '- Change: ' + markdown(c['summary']), '']
    if not out['commits']:
        lines += ['No project-scoped commits are available at HEAD.', '']
    out.update(git_available=True, history='\n'.join(lines))
    if len(out['history']) > HISTORY_LIMIT:
        raise ValueError('Complete Git history exceeds 1000000 characters; history was not truncated.')
    return out


def group(snapshot):
    m, architecture, _, diagrams = snapshot
    return {'architecture': architecture, 'diagrams': [
        {'kind': d['kind'], 'caption': d.get('caption', ''), 'file': d['file'],
         'sha256': hashlib.sha256(data).hexdigest()} for d, data in diagrams]}


@contextmanager
def lock(root):
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def apply(root, proposed, architecture_only=False):
    prefix_check(root)
    draft = load(proposed, root.name)
    overview = draft[0]['generated_description'] or draft[0]['description']
    if len(overview.splitlines()) > 5:
        raise ValueError('Generated user overview must have at most five short lines.')
    for heading in ('## Technologies', '## Architecture Overview', '## Detailed Architecture'):
        if heading not in draft[1]:
            raise ValueError('Architecture must include Technologies, Architecture Overview and Detailed Architecture sections.')
    if not any(d['kind'] == 'mermaid' for d, _ in draft[3]):
        raise ValueError('Proposed architecture must include an editable Mermaid diagram.')
    public_text = '\n'.join([draft[0]['description'], overview, draft[0]['demo_instructions'], draft[1], draft[2],
                              *[data.decode() for d, data in draft[3] if d['kind'] == 'mermaid']])
    if redact(public_text) != public_text:
        raise ValueError('Proposed public metadata appears to contain a secret; remove it before generation.')
    if not architecture_only:
        # All application commits must remain represented. Agent-written summaries may be richer.
        current_facts = facts(root)
        for commit in current_facts['commits']:
            if any(value not in draft[2] for value in (commit['hash'], commit['date'], markdown(commit['committer']))):
                raise ValueError('Proposed history omits a project-scoped commit.')
        if current_facts['uncommitted_files'] and '## Uncommitted changes' not in draft[2]:
            raise ValueError('Proposed history must label uncommitted changes separately.')
        if not current_facts['git_available'] and 'Git history is unavailable' not in draft[2]:
            raise ValueError('Proposed history must state that Git history is unavailable.')
    destination = root / 'metadata'
    if any(root.glob('.metadata-backup-*')):
        raise ValueError('Recover interrupted .metadata-backup-* before applying updates.')
    with lock(root):
        if destination.exists() or destination.is_symlink():
            check_tree(destination)
        existing = load(destination, root.name, partial=True) if (destination/'metadata.json').exists() else None
        if architecture_only and not existing:
            raise ValueError('Architecture-only updates require existing metadata.')
        state = {}
        if existing and (destination / '.generation.json').exists():
            state = json.loads(asset(destination, '.generation.json'))
            if state.get('version') != 1 or not isinstance(state.get('hashes'), dict):
                raise ValueError('Unsupported generation ownership record.')
        hashes = dict(state.get('hashes', {}))
        conflicts = []
        stage = Path(tempfile.mkdtemp(prefix='.metadata-stage-', dir=root))
        backup = root / stage.name.replace('.metadata-stage-', '.metadata-backup-')
        try:
            if destination.exists():
                shutil.copytree(destination, stage, dirs_exist_ok=True)
            if not existing and any((stage/p).exists() for p in ('architecture.md', 'history.md', '.generation.json')):
                raise ValueError('Unmanaged metadata assets already exist; review them before first generation.')
            m = dict(existing[0] if existing else draft[0])
            if not m['display_name']:
                m['display_name'] = draft[0]['display_name']
            if not architecture_only:
                # Migrate the old generated slot only with proof of generation ownership.
                # Otherwise existing description remains manual, including older exports.
                if existing and hashes.get('description') == digest(m['description']):
                    m['description'] = ''
                elif not existing:
                    m['description'] = ''
                m['generated_description'] = overview
                hashes.pop('description', None)
                hashes['generated_description'] = digest(overview)
            for key, old_value, new_value in (
                    ('history', existing[2] if existing else '', draft[2]),
                    ('architecture', group(existing) if existing else {'architecture': '', 'diagrams': []}, group(draft))):
                if architecture_only and key == 'history':
                    continue
                vacant = not old_value if key != 'architecture' else not old_value['architecture'].strip() and not old_value['diagrams']
                if vacant or hashes.get(key) == digest(old_value):
                    if key == 'history':
                        m['history_file'] = 'history.md'
                        (stage/'history.md').write_text(new_value)
                    else:
                        # Retire only previously managed files. All unrelated files survive.
                        if existing:
                            for rel in [existing[0]['architecture_file'], *[d['file'] for d, _ in existing[3]]]:
                                if (stage/rel).is_file(): (stage/rel).unlink()
                        m['architecture_file'] = 'architecture.md'
                        (stage/'architecture.md').write_text(draft[1])
                        m['diagrams'] = []
                        for index, (d, content) in enumerate(draft[3], 1):
                            rel = 'diagrams/' + f'{index:03d}' + ('.mmd' if d['kind'] == 'mermaid' else Path(d['file']).suffix)
                            target = stage/rel
                            if target.exists():
                                raise ValueError('Generated diagram would replace an unrelated asset: ' + rel)
                            target.parent.mkdir(parents=True, exist_ok=True)
                            target.write_bytes(content)
                            m['diagrams'].append({**d, 'file': rel})
                    # Hash the normalized result below, after all files are present.
                    hashes[key] = None
                else:
                    conflicts.append(key)
            # New metadata may reference a screenshot/manual asset supplied by the draft.
            if not existing and m['screenshot']:
                target = stage/m['screenshot']; target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(asset(proposed, m['screenshot']))
            if not (stage/m['architecture_file']).exists():
                (stage/m['architecture_file']).write_text('')
            if not m.get('history_file') or not (stage/m['history_file']).exists():
                m['history_file'] = 'history.md'; (stage/'history.md').write_text('')
            (stage/'metadata.json').write_text(json.dumps(m, ensure_ascii=False, indent=2)+'\n')
            result = load(stage, root.name)
            values = {'generated_description': result[0]['generated_description'], 'history': result[2], 'architecture': group(result)}
            for key in values:
                if key in hashes and hashes[key] is None: hashes[key] = digest(values[key])
            (stage/'.generation.json').write_text(json.dumps({'version': 1, 'hashes': hashes}, sort_keys=True, indent=2)+'\n')
            check_tree(stage)
            for path in [stage, *stage.rglob('*')]:
                path.chmod(0o2770 if path.is_dir() else 0o660)
            if destination.exists(): destination.rename(backup)
            try:
                stage.rename(destination)
            except BaseException:
                if backup.exists(): backup.rename(destination)
                raise
            if backup.exists(): shutil.rmtree(backup)
        finally:
            if stage.exists(): shutil.rmtree(stage)
    return {'updated': True, 'conflicts': conflicts,
            'import_command': f'/u01/apps/catalog/catalog.sh metadata import_in_db /u01/apps/{root.name}'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['inspect', 'validate', 'apply'])
    parser.add_argument('project')
    parser.add_argument('--draft', type=Path, help='Proposed export-format metadata directory (outside the project).')
    parser.add_argument('--architecture-only', action='store_true', help='Apply only architecture and diagrams; preserve overview and history.')
    args = parser.parse_args()
    if args.architecture_only and args.command != 'apply':
        parser.error('--architecture-only is only supported with apply')
    try:
        root = safe_root(args.project)
        if args.command == 'inspect':
            result = facts(root)
        elif args.command == 'validate':
            prefix_check(root)
            load(args.draft or root/'metadata', root.name)
            result = {'valid': True}
        else:
            if not args.draft: raise ValueError('--draft is required for apply.')
            proposed = Path(os.path.abspath(args.draft))
            if proposed.is_relative_to(root):
                raise ValueError('Keep proposed metadata outside the project to avoid contaminating Git facts.')
            result = apply(root, proposed, architecture_only=args.architecture_only)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    except (ValueError, OSError, KeyError, TypeError) as error:
        # Do not include file contents, credentials or subprocess stderr.
        print(json.dumps({'error': str(error)}))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
