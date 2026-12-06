import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.TreeSet;
import java.util.stream.Collectors;
import java.util.stream.Stream;
import se.krka.kahlua.luaj.compiler.LuaCompiler;
import se.krka.kahlua.vm.LuaClosure;
import se.krka.kahlua.vm.Prototype;

/**
 * Build-time Lua check with the game's own compiler (Kahlua), so that what passes here also parses in
 * game. Compiles only; nothing is executed.
 *
 * 1. Syntax: every file must compile.
 * 2. Globals: every global the code reads or writes must be listed in the globals file (game API, Lua
 *    standard library, our own Hivelight table). A name missing there is almost always a forgotten
 *    "local X = H.X" or a typo (0.3.0: Nests.lua used Config without declaring it, every planFor failed).
 *
 * <pre>java -cp projectzomboid.jar tools/LuaCheck.java mod/42/media/lua tools/lua-globals.txt</pre>
 *
 * Exit code 0 = all good, 1 = errors.
 */
public final class LuaCheck {
    private static final int OP_GETGLOBAL = 5;
    private static final int OP_SETGLOBAL = 7;

    public static void main(String[] args) throws IOException {
        if (args.length < 1 || args.length > 2) {
            System.err.println("usage: LuaCheck <lua folder> [globals file]");
            System.exit(2);
        }
        Set<String> known = new TreeSet<>();
        if (args.length == 2) {
            for (String line : Files.readAllLines(Path.of(args[1]), StandardCharsets.UTF_8)) {
                String s = line.replaceAll("#.*", "").trim();
                if (!s.isEmpty()) known.addAll(List.of(s.split("\\s+")));
            }
        }
        List<Path> files;
        try (Stream<Path> s = Files.walk(Path.of(args[0]))) {
            files = s.filter(p -> p.toString().endsWith(".lua")).sorted().toList();
        }
        int errors = 0;
        Map<String, Set<String>> unknown = new TreeMap<>();   // global -> "file:line"
        for (Path f : files) {
            String source = Files.readString(f, StandardCharsets.UTF_8);
            LuaClosure closure;
            try {
                closure = LuaCompiler.loadstring(source, f.toString(), null);
            } catch (Throwable t) {
                errors++;
                System.err.println("[LuaCheck] " + f + ": " + t.getMessage());
                continue;
            }
            if (args.length == 2) collect(closure.prototype, f.getFileName().toString(), known, unknown);
        }
        for (Map.Entry<String, Set<String>> e : unknown.entrySet()) {
            errors++;
            System.err.println("[LuaCheck] unknown global '" + e.getKey() + "' at "
                + e.getValue().stream().collect(Collectors.joining(", "))
                + " (forgotten local? if it is a real game global, add it to the globals file)");
        }
        System.out.println("[LuaCheck] " + files.size() + " files, " + errors + " errors"
            + (args.length == 2 ? ", globals checked against " + known.size() + " known names" : ""));
        System.exit(errors == 0 ? 0 : 1);
    }

    private static void collect(Prototype p, String file, Set<String> known, Map<String, Set<String>> unknown) {
        for (int pc = 0; pc < p.code.length; pc++) {
            int i = p.code[pc];
            int op = i & 63;
            if (op == OP_GETGLOBAL || op == OP_SETGLOBAL) {
                Object name = p.constants[i >>> 14];
                if (name instanceof String s && !known.contains(s)) {
                    int line = p.lines != null && pc < p.lines.length ? p.lines[pc] : -1;
                    unknown.computeIfAbsent(s, k -> new TreeSet<>()).add(file + ":" + line);
                }
            }
        }
        if (p.prototypes != null) for (Prototype child : p.prototypes) collect(child, file, known, unknown);
    }
}
