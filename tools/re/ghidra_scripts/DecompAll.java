// Usage: -postScript DecompAll.java <out dir> [start end]
// Pseudo-C of every function (or those starting in [start, end)) to <out dir>/<address>.c.
// Resumable: a function whose file already exists is skipped. Thunks and import stubs are left out.
// @category vw
import ghidra.app.decompiler.*;
import ghidra.app.script.GhidraScript;
import ghidra.program.model.listing.*;
import java.io.*;
import java.nio.charset.StandardCharsets;

public class DecompAll extends GhidraScript {
    @Override
    public void run() throws Exception {
        String[] args = getScriptArgs();
        File dir = new File(args[0]);
        dir.mkdirs();
        long start = args.length > 2 ? Long.decode(args[1]) : 0, end = args.length > 2 ? Long.decode(args[2]) : 0x7f0000000L;
        DecompInterface d = new DecompInterface();
        DecompileOptions opt = new DecompileOptions();
        opt.grabFromProgram(currentProgram);
        d.setOptions(opt);
        d.openProgram(currentProgram);
        int done = 0, failed = 0, skipped = 0;
        long t0 = System.currentTimeMillis();
        for (Function f : currentProgram.getListing().getFunctions(true)) {
            if (monitor.isCancelled()) break;
            long a = f.getEntryPoint().getOffset();
            if (a < start || a >= end || f.isThunk() || f.isExternal()) continue;
            File out = new File(dir, "0x" + Long.toHexString(a) + ".c");
            if (out.exists()) { skipped++; continue; }
            DecompileResults r = d.decompileFunction(f, 60, monitor);
            String text;
            if (r != null && r.decompileCompleted()) text = r.getDecompiledFunction().getC();
            else { text = "// decompile failed: " + (r == null ? "null" : r.getErrorMessage()) + "\n"; failed++; }
            try (Writer w = new OutputStreamWriter(new FileOutputStream(out), StandardCharsets.UTF_8)) {
                w.write("// " + f.getName() + " @ 0x" + Long.toHexString(a) + " size " + f.getBody().getNumAddresses() + "\n");
                w.write(text);
            }
            if (++done % 2000 == 0) println("DecompAll: " + done + " (" + (System.currentTimeMillis() - t0) / 1000 + " s)");
        }
        d.dispose();
        println("DecompAll: " + done + " written, " + failed + " failed, " + skipped + " already there");
    }
}
