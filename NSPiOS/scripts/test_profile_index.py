"""Checks that supplemental profile directories merge without overriding upstream entries."""
import subprocess
import sys
import tempfile
from pathlib import Path

script = Path(__file__).with_name('make_profile_index.py')
header = '# tid\tname\troute\tstatus\tversion\tversion_name\tshader_versions\tmain_builds'
tinykin = '0100A73016576000'

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    upstream = root / 'upstream'
    extra = root / 'extra'
    output = root / 'profiles_index.tsv'

    def profile(source, tid, content):
        directory = source / tid
        directory.mkdir(parents=True)
        (directory / 'game.tsv').write_text(content, encoding='utf-8')

    profile(upstream, tinykin, '\n'.join([
        'name\tTinykin',
        'package\tv262144',
        'shader_versions\tv262144',
        'build\tv262144\t1.1.1\tmain=0123456789abcdef',
    ]) + '\n')
    profile(extra, tinykin, 'name\tStale Tinykin profile\n')
    profile(extra, '0100000000000001', 'name\tExtra game\n')

    subprocess.run([sys.executable, '-I', str(script), str(upstream), str(output), str(extra)], check=True)
    lines = output.read_text(encoding='utf-8').splitlines()
    assert lines[0] == header
    rows = {line.split('\t', 1)[0]: line.split('\t') for line in lines[1:]}
    assert len(rows) == 2
    assert rows[tinykin][1:7] == ['Tinykin', 'nvn', 'ok', '262144', '1.1.1', '262144']
    assert rows[tinykin][7] == '0123456789abcdef'
    assert rows['0100000000000001'][1] == 'Extra game'

print('test_profile_index: ok')
