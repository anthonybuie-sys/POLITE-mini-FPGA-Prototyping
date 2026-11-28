#!/usr/bin/env python3
"""Run an actual HDL compile + simulation against the repository's six RTL files."""
from pathlib import Path
import argparse
import hashlib
import re
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
RTL = ('tt_um_polite_mini.sv', 'polite_ctrl.sv', 'polite_pe.sv',
       'polite_dbg.sv', 'polite_outbuf.sv', 'polite_outmux.sv')

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--src', type=Path, default=HERE.parent / 'src')
    ap.add_argument('--sim', choices=['auto', 'vivado', 'iverilog'], default='auto')
    ap.add_argument('--build', action='store_true', help='Run Vivado implementation only after simulation passes')
    a = ap.parse_args()
    sources = [str((a.src / f).resolve()) for f in RTL] + [str(HERE / f) for f in ('basys3_top.sv','tb_basys3.sv')]
    missing = [f for f in sources if not Path(f).is_file()]
    if missing: sys.exit('Missing source files: ' + ', '.join(missing))
    if a.build:
        (HERE/'build'/'polite_basys3.bit').unlink(missing_ok=True)
    work = HERE / 'sim_build'
    work.mkdir(exist_ok=True)
    def run(args):
        print('+', ' '.join(args), flush=True)
        result = subprocess.run(args, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
        print(result.stdout, end='')
        with (work/'verify.log').open('a', encoding='utf-8') as f:
            f.write('+ ' + ' '.join(args) + '\n' + result.stdout + '\n')
        if result.returncode: sys.exit(f'Command failed (exit {result.returncode}); see {work / "verify.log"}')
        return result.stdout
    source_hashes = '\n'.join(f'{hashlib.sha256(Path(f).read_bytes()).hexdigest()}  {f}' for f in sources)
    (work/'verify.log').write_text('Source SHA-256 fingerprints:\n' + source_hashes + '\n', encoding='utf-8')
    have_vivado = all(shutil.which(x) for x in ('xvlog','xelab','xsim'))
    have_iverilog = all(shutil.which(x) for x in ('iverilog','vvp'))
    if a.sim == 'vivado' or (a.sim == 'auto' and have_vivado):
        if not have_vivado: sys.exit('Source Vivado settings or open a Vivado command prompt first.')
        run(['xvlog','--sv',*sources])
        run(['xelab','tb_basys3','-s','polite_fpga_sim','-debug','typical'])
        output=run(['xsim','polite_fpga_sim','-runall'])
    elif a.sim == 'iverilog' or (a.sim == 'auto' and have_iverilog):
        if not have_iverilog: sys.exit('Install Icarus Verilog first.')
        run(['iverilog','-g2012','-Wall','-s','tb_basys3','-o','sim.vvp',*sources])
        output=run(['vvp','sim.vvp'])
    else:
        sys.exit('No HDL simulator on PATH (Vivado xvlog/xelab/xsim or iverilog/vvp).')
    if 'POLITE_FPGA_TESTS_PASSED' not in output or re.search(r'^\s*FATAL:', output, flags=re.MULTILINE|re.IGNORECASE):
        sys.exit('Simulation did not report a clean PASS. Inspect verify.log.')
    print('HDL compile and all simulation checks passed.')
    if a.build:
        if not shutil.which('vivado'): sys.exit('Vivado is required to generate a bitstream.')
        build = run(['vivado','-mode','batch','-source',str(HERE/'build.tcl'),'-tclargs',str(a.src.resolve())])
        if 'BITSTREAM_READY' not in build or not (HERE/'build'/'polite_basys3.bit').is_file():
            sys.exit('Build did not produce the expected bitstream.')
        print('FPGA bitstream generated after successful HDL simulation and timing checks.')

if __name__ == '__main__': main()
