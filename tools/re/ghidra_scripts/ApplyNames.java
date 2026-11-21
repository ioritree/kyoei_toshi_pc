// Usage: -postScript ApplyNames.java <names.tsv>   (project opened writable, without -readOnly)
// Names worked out by hand: lines "address<TAB>name" ('#' comments). Renames the function at the
// address, or adds a label when no function starts there. Run before ExportIndex.
// @category vw
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;
import ghidra.program.model.symbol.SourceType;
import java.nio.file.*;

public class ApplyNames extends GhidraScript {
    @Override
    public void run() throws Exception {
        int renamed = 0, labelled = 0;
        for (String line : Files.readAllLines(Paths.get(getScriptArgs()[0]))) {
            line = line.trim();
            if (line.isEmpty() || line.startsWith("#")) continue;
            String[] p = line.split("\t");
            if (p.length < 2) continue;
            Address a = toAddr(Long.decode(p[0].trim()));
            Function f = getFunctionAt(a);
            if (f != null) { f.setName(p[1].trim(), SourceType.USER_DEFINED); renamed++; }
            else { createLabel(a, p[1].trim(), true, SourceType.USER_DEFINED); labelled++; }
        }
        println("ApplyNames: " + renamed + " functions renamed, " + labelled + " labels");
    }
}
