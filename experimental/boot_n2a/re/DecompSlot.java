// DecompSlot.java - ghidra headless script: decompile every function of the
// FP6 abl (LinuxLoader.efi) that references one of the slot-switch debug
// strings, plus its direct callees, into one C file. read-only analysis.
//
// run (ghidra refuses project paths containing a dot-folder like ~/.tmp):
//   P=~/scratch/ghidra-fp6-abl; mkdir -p $P; cp LinuxLoader.efi DecompSlot.java $P/
//   cd $P && nix shell nixpkgs#ghidra -c ghidra-analyzeHeadless $P abl \
//     -import $P/LinuxLoader.efi -scriptPath $P -postScript DecompSlot.java $P/slot-decomp.c
//
// on 16.115 the hits are: SetActiveSlot 0x176b0, FindBootableSlot 0x1864c,
// GetMultiSlotPartsList 0x1c4ec, GetActiveSlot 0x14c28,
// HandleActiveSlotUnbootable 0x181c4 (no symbols - names from the strings).
import ghidra.app.script.GhidraScript;
import ghidra.app.decompiler.*;
import ghidra.program.model.listing.*;
import ghidra.program.model.symbol.*;
import ghidra.program.model.address.*;
import java.io.*;
import java.util.*;

public class DecompSlot extends GhidraScript {
  @Override
  public void run() throws Exception {
    String[] needles = {
      "Switching the boot lun from 1 to 2", "Alternate slot %s, New slot %s",
      "Boot lun mismatch switch from 1 to 2", "MultiSlot %a, partition name %s",
      "Active Slot %s is bootable, retry count %ld", "HandleActiveSlotUnbootable: Rebooting",
      "A/B retry count NOT decremented", "GetActiveSlot: found active slot %s, priority %d",
      "Boot lun: %x and BootableSlot: %s do not match"
    };
    String outPath = getScriptArgs()[0];
    Map<String, Function> funcs = new LinkedHashMap<>();
    Map<Function, String> why = new HashMap<>();
    for (Data d : currentProgram.getListing().getDefinedData(true)) {
      if (!d.hasStringValue()) continue;
      Object v = d.getValue();
      if (!(v instanceof String)) continue;
      for (String n : needles) {
        if (!((String) v).contains(n)) continue;
        for (Reference r : getReferencesTo(d.getAddress())) {
          Function f = getFunctionContaining(r.getFromAddress());
          if (f == null) continue;
          funcs.putIfAbsent(f.getEntryPoint().toString(), f);
          why.merge(f, n, (a, b) -> a.contains(b) ? a : a + " | " + b);
        }
      }
    }
    // direct callees of the hits (SwapPtnGuid, MarkPtnActive, ...)
    List<Function> hits = new ArrayList<>(funcs.values());
    for (Function f : hits)
      for (Function c : f.getCalledFunctions(monitor))
        if (!c.isThunk() && c.getBody().getNumAddresses() < 1200)
          funcs.putIfAbsent(c.getEntryPoint().toString(), c);
    DecompInterface di = new DecompInterface();
    di.openProgram(currentProgram);
    try (PrintWriter pw = new PrintWriter(new FileWriter(outPath))) {
      for (Function f : funcs.values()) {
        DecompileResults res = di.decompileFunction(f, 120, monitor);
        pw.println("// ===== " + f.getName() + " @ " + f.getEntryPoint()
                   + (why.containsKey(f) ? "   [refs: " + why.get(f) + "]" : "   [callee]"));
        pw.println(res.decompileCompleted() ? res.getDecompiledFunction().getC() : "// decompile failed");
      }
    }
    println("wrote " + funcs.size() + " functions to " + outPath);
  }
}
