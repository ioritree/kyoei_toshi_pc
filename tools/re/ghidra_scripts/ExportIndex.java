// Usage: -postScript ExportIndex.java <out dir>
// Text index of the analysed program for grep and for tools: symbols.tsv (address, size, name),
// functions.tsv (one line per function: callers, callees, imports called, strings used),
// calls.tsv (every call site), and strings.tsv (defined strings with the functions that use them).
// Addresses are PS4 virtual addresses (eboot_ghidra.elf: image base 0).
// @category vw
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.*;
import ghidra.program.model.listing.*;
import ghidra.program.model.symbol.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.*;

public class ExportIndex extends GhidraScript {
    static String hex(Address a) { return "0x" + Long.toHexString(a.getOffset()); }

    static String clean(String s, int max) {
        StringBuilder b = new StringBuilder();
        for (char c : s.toCharArray()) {
            if (b.length() >= max) { b.append("..."); break; }
            if (c == '\t') b.append("\\t"); else if (c == '\n') b.append("\\n");
            else if (c == '\r') b.append("\\r"); else if (c < 0x20) b.append('.'); else b.append(c);
        }
        return b.toString();
    }

    PrintWriter open(File dir, String name, String header) throws IOException {
        PrintWriter w = new PrintWriter(new BufferedWriter(new OutputStreamWriter(
            new FileOutputStream(new File(dir, name)), StandardCharsets.UTF_8)));
        w.print(header + "\n");
        return w;
    }

    @Override
    public void run() throws Exception {
        File dir = new File(getScriptArgs()[0]);
        dir.mkdirs();
        Listing listing = currentProgram.getListing();
        ReferenceManager refs = currentProgram.getReferenceManager();

        // Strings first: function entry -> strings it references.
        Map<Address, List<String>> fnStrings = new HashMap<>();
        PrintWriter ws = open(dir, "strings.tsv", "# address\tfunctions\ttext");
        DataIterator it = listing.getDefinedData(true);
        int nstr = 0;
        while (it.hasNext() && !monitor.isCancelled()) {
            Data d = it.next();
            Object v = d.getValue();
            if (!(v instanceof String)) continue;
            String text = (String) v;
            if (text.length() < 2) continue;
            Set<String> users = new LinkedHashSet<>();
            for (Reference r : refs.getReferencesTo(d.getAddress())) {
                Function f = getFunctionContaining(r.getFromAddress());
                if (f == null) continue;
                users.add(hex(f.getEntryPoint()));
                fnStrings.computeIfAbsent(f.getEntryPoint(), k -> new ArrayList<>()).add(clean(text, 60));
            }
            ws.print(hex(d.getAddress()) + "\t" + String.join(",", users) + "\t" + clean(text, 300) + "\n");
            nstr++;
        }
        ws.close();

        PrintWriter wsym = open(dir, "symbols.tsv", "# address\tsize\tname");
        PrintWriter wf = open(dir, "functions.tsv",
            "# address\tsize\tname\tcallers\tcallees\timports\tstrings\tdata_refs");
        PrintWriter wc = open(dir, "calls.tsv", "# call_site\tcaller\tcallee\tcallee_name");
        int nfn = 0;
        for (Function f : listing.getFunctions(true)) {
            if (monitor.isCancelled()) break;
            if (f.isExternal()) continue;
            Address e = f.getEntryPoint();
            long size = f.getBody().getNumAddresses();
            Set<String> callees = new TreeSet<>(), imports = new TreeSet<>();
            for (Function c : f.getCalledFunctions(monitor)) {
                Function t = c.isThunk() ? c.getThunkedFunction(true) : c;
                if (t == null) t = c;
                // Import calls go through small in-image jump stubs that LabelImports named.
                boolean ext = t.isExternal() || t.getEntryPoint().getOffset() >= 0x7f0000000L ||
                    (c.getBody().getNumAddresses() <= 16 && !c.getName().startsWith("FUN_"));
                if (ext) imports.add(t.getName());
                else callees.add(c.getName().startsWith("FUN_") ? hex(c.getEntryPoint()) : c.getName() + "@" + hex(c.getEntryPoint()));
            }
            InstructionIterator ins = listing.getInstructions(f.getBody(), true);
            while (ins.hasNext()) {
                Instruction in = ins.next();
                for (Reference r : in.getReferencesFrom()) {
                    if (!r.getReferenceType().isCall()) continue;
                    Function c = getFunctionAt(r.getToAddress());
                    Function t = c != null && c.isThunk() ? c.getThunkedFunction(true) : c;
                    String name = t != null ? t.getName() : (c != null ? c.getName() : "?");
                    wc.print(hex(in.getAddress()) + "\t" + hex(e) + "\t" + hex(r.getToAddress()) + "\t" + name + "\n");
                }
            }
            // Non-call references to the entry: vtable slots, function-pointer tables, address loads.
            List<String> dataRefs = new ArrayList<>();
            int ndata = 0;
            for (Reference r : refs.getReferencesTo(e)) {
                RefType rt = r.getReferenceType();
                if (rt.isCall() || rt.isJump() || rt.isFlow()) continue;
                if (++ndata <= 6) dataRefs.add(hex(r.getFromAddress()));
            }
            if (ndata > 6) dataRefs.add("+" + (ndata - 6));
            int callers = 0;
            for (Reference r : refs.getReferencesTo(e)) if (r.getReferenceType().isCall()) callers++;
            List<String> strs = fnStrings.getOrDefault(e, Collections.emptyList());
            String strCol = clean(String.join(" | ", strs.subList(0, Math.min(8, strs.size()))), 400);
            wsym.print(hex(e) + "\t" + size + "\t" + f.getName() + "\n");
            wf.print(hex(e) + "\t" + size + "\t" + f.getName() + "\t" + callers + "\t" +
                String.join(",", callees) + "\t" + String.join(",", imports) + "\t" + strCol + "\t" + String.join(",", dataRefs) + "\n");
            nfn++;
        }
        wsym.close(); wf.close(); wc.close();
        println("ExportIndex: " + nfn + " functions, " + nstr + " strings -> " + dir);
    }
}
