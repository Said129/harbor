import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.Base64;
import java.util.prefs.Preferences;
import java.util.regex.Pattern;

/**
 * Starts the Suwayomi server in this process and asks it what Harbor would ask, timing each step.
 * Lines that begin with "· ", BIEN, FALLO or FIN are the result; everything else is the server's own log.
 */
public class Launch {
    private static final PrintStream OUT = new PrintStream(new FileOutputStream(FileDescriptor.out), true, StandardCharsets.UTF_8);
    private static final String SERVER = "http://127.0.0.1:4567";
    private static final String EXTENSION = "eu.kanade.tachiyomi.extension.all.mangaplus";
    private static volatile Throwable crashed;

    /** The app's memory in bytes, which only the phone can tell. */
    private static native long footprint();

    private static String authorization = "";

    public static void main(String[] args) throws Exception {
        run(args[0], args[1], args[2]);
        System.exit(0);
    }

    public static void run(String home, String work, String password) {
        long all = System.nanoTime();
        OUT.println("· Java " + System.getProperty("java.version") + " · " + System.getProperty("os.name") + " " + System.getProperty("os.arch")
            + " · memoria máxima " + Runtime.getRuntime().maxMemory() / 1048576 + " MB");
        authorization = "Basic " + Base64.getEncoder().encodeToString((HarborServer.USER + ":" + password).getBytes(StandardCharsets.UTF_8));
        try {
            start(home, work, password);
            ask();
        } catch (Throwable error) {
            OUT.println("FALLO " + error);
            for (Throwable cause = error.getCause(); cause != null; cause = cause.getCause()) OUT.println("FALLO  por: " + cause);
        }
        OUT.println("FIN · total " + seconds(all) + memory());
    }

    private static void start(String home, String work, String password) throws Exception {
        OUT.println("· Arrancando Suwayomi...");
        long begin = System.nanoTime();
        HarborServer.run(home, work, password);
        long next = 15;
        while (true) {
            if (HarborServer.failure != null) throw new IllegalStateException("Suwayomi no arrancó", HarborServer.failure);
            try {
                // The plain web API answers as soon as the server is up; GraphQL finishes getting ready after it.
                get("/api/v1/settings/about");
                break;
            } catch (IOException waiting) {
                long elapsed = (System.nanoTime() - begin) / 1_000_000_000;
                if (elapsed > 600) throw new IllegalStateException("Suwayomi no contestó en 10 minutos", waiting);
                if (elapsed >= next) {
                    OUT.println("· esperando al servidor: " + elapsed + " s" + memory());
                    next += 15;
                }
                Thread.sleep(500);
            }
        }
        OUT.println("BIEN  Suwayomi encendido: " + seconds(begin) + memory());
        step("Guardar preferencias", () -> {
            var node = Preferences.userRoot().node("harbor/prueba");
            node.put("guardado", "sí");
            node.flush();
            if (!node.get("guardado", "no").equals("sí") || !Files.exists(Path.of(work, "suwayomi/prefs/user/n-harbor/n-prueba/values.properties")))
                throw new IllegalStateException("no se guardaron");
            return "";
        });
    }

    private static void ask() throws Exception {
        step("GraphQL listo", () -> {
            checked(gql("query { aboutServer { name version } }"));
            return "";
        });
        step("Añadir Keiyoushi", () -> {
            var reply = gql("query { extensionStores { nodes { indexUrl } } }");
            if (!reply.contains("keiyoushi"))
                checked(gql("mutation { addExtensionStore(input: { indexUrl: \"https://github.com/keiyoushi/extensions/raw/repo/index.pb\" }) { extensionStore { name } } }"));
            return "";
        });
        step("Descargar la lista de extensiones", () -> {
            checked(gql("mutation { fetchExtensions(input: {}) { clientMutationId } }"));
            return "";
        });
        step("Instalar MANGA Plus", () -> {
            checked(gql("mutation { updateExtension(input: { id: \"" + EXTENSION + "\", patch: { install: true } }) { extension { isInstalled } } }"));
            return "";
        });
        var source = new String[1];
        var manga = new String[1];
        var chapter = new String[1];
        var page = new String[1];
        step("Manga populares", () -> {
            source[0] = first(checked(gql("query { sources { nodes { id lang name } } }")), "\\{\"id\":\"(\\d+)\",\"lang\":\"es\",\"name\":\"MANGA Plus[^\"]*\"\\}");
            var reply = checked(gql("mutation { fetchSourceManga(input: { source: \"" + source[0] + "\", type: POPULAR, page: 1 }) { mangas { id } } }"));
            manga[0] = first(reply, "\"id\":(\\d+)");
            return Pattern.compile("\"id\":").matcher(reply).results().count() + " títulos";
        });
        step("Ficha de un manga", () -> {
            checked(gql("mutation { fetchMangaAndChapters(input: { id: " + manga[0] + ", fetchManga: true, fetchChapters: false }) { manga { title } } }"));
            return "";
        });
        step("Capítulos", () -> {
            var reply = checked(gql("mutation { fetchChapters(input: { mangaId: " + manga[0] + " }) { chapters { id } } }"));
            chapter[0] = first(reply, "\"id\":(\\d+)");
            return Pattern.compile("\"id\":").matcher(reply).results().count() + " capítulos";
        });
        step("Páginas de un capítulo", () -> {
            var reply = checked(gql("mutation { fetchChapterPages(input: { chapterId: " + chapter[0] + " }) { pages } }"));
            page[0] = first(reply, "\"pages\":\\[\"([^\"]+)\"");
            return "";
        });
        step("Descargar una página", () -> get(page[0]));
        step("Otra búsqueda", () -> {
            checked(gql("mutation { fetchSourceManga(input: { source: \"" + source[0] + "\", type: LATEST, page: 1 }) { mangas { id } } }"));
            return "";
        });
        // What is done after iOS closes the port, tried with the port still open.
        step("Cerrar y reabrir el puerto", () -> {
            var reopen = (Runnable) Class.forName("suwayomi.tachidesk.server.JavalinSetup").getField("reopen").get(null);
            reopen.run();
            get("/api/v1/settings/about");
            return "";
        });
        OUT.println("· El servidor sigue encendido mientras la app esté abierta.");
    }

    private interface Step { String run() throws Exception; }

    private static void step(String name, Step step) {
        long begin = System.nanoTime();
        try {
            String detail = step.run();
            OUT.println("BIEN  " + name + ": " + seconds(begin) + (detail.isEmpty() ? "" : "  (" + detail + ")"));
        } catch (Throwable error) {
            OUT.println("FALLO " + name + " (" + seconds(begin) + "): " + error);
        }
    }

    private static String gql(String query) throws IOException {
        var connection = (HttpURLConnection) URI.create(SERVER + "/api/graphql").toURL().openConnection();
        connection.setRequestMethod("POST");
        connection.setRequestProperty("Authorization", authorization);
        connection.setRequestProperty("Content-Type", "application/json");
        connection.setConnectTimeout(2_000);
        connection.setReadTimeout(300_000);
        connection.setDoOutput(true);
        var body = "{\"query\":\"" + query.replace("\\", "\\\\").replace("\"", "\\\"") + "\"}";
        try (var out = connection.getOutputStream()) {
            out.write(body.getBytes(StandardCharsets.UTF_8));
        }
        try (var in = connection.getInputStream()) {
            return new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    private static String checked(String reply) {
        if (reply.contains("\"errors\"")) {
            String message = first(reply, "\"message\":\"((?:[^\"\\\\]|\\\\.){0,300})");
            int end = message.indexOf("\\n");
            throw new IllegalStateException(end < 0 ? message : message.substring(0, end));
        }
        return reply;
    }

    private static String first(String text, String pattern) {
        var matcher = Pattern.compile(pattern).matcher(text);
        if (!matcher.find()) throw new IllegalStateException("no está en la respuesta: " + text.substring(0, Math.min(200, text.length())));
        return matcher.group(1);
    }

    private static String get(String path) throws IOException {
        var connection = (HttpURLConnection) URI.create(SERVER + path).toURL().openConnection();
        connection.setRequestProperty("Authorization", authorization);
        connection.setReadTimeout(300_000);
        try (var in = connection.getInputStream()) {
            return connection.getContentType() + ", " + in.readAllBytes().length / 1024 + " KB";
        }
    }

    private static String seconds(long begin) {
        return Math.round((System.nanoTime() - begin) / 10_000_000.0) / 100.0 + " s";
    }

    private static String memory() {
        try {
            return " · la app ocupa " + footprint() / 1048576 + " MB";
        } catch (UnsatisfiedLinkError elsewhere) {
            return "";
        }
    }
}
