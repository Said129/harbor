import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.regex.Pattern;
import java.util.zip.*;

/** Checks that Java can do, on the phone, what a Suwayomi server needs, and how long each part takes. */
public class Probe {
    private static final PrintStream OUT = new PrintStream(new FileOutputStream(FileDescriptor.out), true, StandardCharsets.UTF_8);

    private interface Step { String run() throws Exception; }

    private static void step(String name, Step step) {
        long start = System.nanoTime();
        try {
            String detail = step.run();
            OUT.println("BIEN  " + name + ": " + seconds(start) + (detail.isEmpty() ? "" : "  (" + detail + ")"));
        } catch (Throwable error) {
            OUT.println("FALLO " + name + ": " + error);
            for (Throwable cause = error.getCause(); cause != null; cause = cause.getCause()) OUT.println("      por: " + cause);
        }
    }

    private static String seconds(long start) {
        return Math.round((System.nanoTime() - start) / 10_000_000.0) / 100.0 + " s";
    }

    public static void main(String[] args) {
        run(args[0], args[1]);
    }

    public static void run(String bundle, String work) {
        long all = System.nanoTime();
        OUT.println("Java " + System.getProperty("java.version") + " · " + System.getProperty("java.vm.info")
            + " · " + System.getProperty("os.arch") + " · memoria máxima " + Runtime.getRuntime().maxMemory() / 1048576 + " MB");

        step("Cálculo", () -> {
            long x = 0;
            for (int i = 0; i < 30_000_000; i++) x += i ^ (x >> 3);
            return x == 0 ? "cero" : "";
        });
        step("Leer y analizar texto", () -> {
            StringBuilder json = new StringBuilder("[");
            for (int i = 0; i < 4000; i++)
                json.append("{\"id\":").append(i).append(",\"title\":\"Manga ").append(i % 500).append("\",\"author\":\"Autor\"},");
            var titles = new HashMap<String, Integer>();
            var matcher = Pattern.compile("\"title\":\"([^\"]+)\"").matcher(json);
            while (matcher.find()) titles.merge(matcher.group(1), 1, Integer::sum);
            return titles.size() + " títulos en " + json.length() / 1024 + " KB";
        });
        step("Objetos y ordenar", () -> {
            var items = new ArrayList<String>();
            var random = new Random(1);
            for (int i = 0; i < 100_000; i++) items.add("capitulo-" + random.nextInt(1_000_000));
            Collections.sort(items);
            return items.size() + " elementos";
        });
        step("Varios hilos a la vez", () -> {
            var pool = Executors.newFixedThreadPool(8);
            var tasks = new ArrayList<Callable<Long>>();
            for (int t = 0; t < 8; t++) tasks.add(() -> { long s = 0; for (int i = 0; i < 1_000_000; i++) s += i; return s; });
            long total = 0;
            for (var result : pool.invokeAll(tasks)) total += result.get();
            pool.shutdown();
            return total > 0 ? "8 hilos" : "";
        });
        step("Cargar una extensión nueva", () -> {
            Path copy = Path.of(work, "plugin.jar");
            Files.copy(Path.of(bundle, "plugin.jar"), copy, StandardCopyOption.REPLACE_EXISTING);
            try (var loader = new URLClassLoader(new URL[] { copy.toUri().toURL() })) {
                return (String) loader.loadClass("Plugin").getMethod("hello").invoke(null);
            }
        });
        step("Guardar y leer comprimidos", () -> {
            Path file = Path.of(work, "prueba.zip");
            try (var zip = new ZipOutputStream(Files.newOutputStream(file))) {
                byte[] page = new byte[64 * 1024];
                new Random(2).nextBytes(page);
                for (int i = 0; i < 100; i++) { zip.putNextEntry(new ZipEntry("pagina-" + i)); zip.write(page); zip.closeEntry(); }
            }
            long bytes = 0;
            try (var zip = new ZipFile(file.toFile())) {
                for (var entry : Collections.list(zip.entries())) bytes += zip.getInputStream(entry).readAllBytes().length;
            }
            Files.delete(file);
            return bytes / 1048576 + " MB";
        });
        step("Servidor dentro del móvil", () -> {
            try (var server = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))) {
                var thread = new Thread(() -> {
                    while (true) {
                        try (var socket = server.accept()) {
                            var in = new BufferedReader(new InputStreamReader(socket.getInputStream(), StandardCharsets.US_ASCII));
                            for (String line = in.readLine(); line != null && !line.isEmpty(); line = in.readLine()) { }
                            socket.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".getBytes(StandardCharsets.US_ASCII));
                        } catch (IOException closed) { return; }
                    }
                });
                thread.setDaemon(true);
                thread.start();
                var url = URI.create("http://127.0.0.1:" + server.getLocalPort() + "/").toURL();
                for (int i = 0; i < 20; i++) try (var in = url.openStream()) { in.readAllBytes(); }
                return "20 peticiones";
            }
        });
        step("Internet seguro (HTTPS)", () -> {
            var connection = (HttpURLConnection) URI.create("https://example.com/").toURL().openConnection();
            connection.setConnectTimeout(20_000);
            connection.setReadTimeout(20_000);
            try (var in = connection.getInputStream()) {
                return "respuesta " + connection.getResponseCode() + ", " + in.readAllBytes().length + " bytes";
            }
        });
        step("Memoria", () -> {
            var blocks = new ArrayList<byte[]>();
            for (int i = 0; i < 200; i++) blocks.add(new byte[1024 * 1024]);
            return blocks.size() + " MB reservados";
        });
        OUT.println("FIN · total " + seconds(all));
    }
}
