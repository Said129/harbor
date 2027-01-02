import java.io.IOException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.nio.file.*;

/**
 * Starts the Suwayomi server inside the app that holds this Java. It answers only on the device itself,
 * and only to who knows the password the app chose for this launch.
 */
public class HarborServer {
    public static final int PORT = 4567;
    public static final String USER = "harbor";
    /** Why the server's own start failed, if it did after run had returned. */
    static volatile Throwable failure;

    public static void run(String home, String work, String password) throws Exception {
        // A server that cannot open its port ends the whole process: find out first.
        try (var free = new ServerSocket(PORT, 1, InetAddress.getByName("127.0.0.1"))) {
            // Nothing to do: opening it was the question.
        } catch (IOException taken) {
            throw new IOException("El puerto " + PORT + " ya está en uso", taken);
        }
        String prefix = "suwayomi.tachidesk.config.server.";
        Path root = Files.createDirectories(Path.of(work, "suwayomi"));
        System.setProperty(prefix + "rootDir", root.toString());
        System.setProperty(prefix + "ip", "127.0.0.1");
        System.setProperty(prefix + "port", String.valueOf(PORT));
        System.setProperty(prefix + "systemTrayEnabled", "false");
        System.setProperty(prefix + "initialOpenInBrowserEnabled", "false");
        System.setProperty(prefix + "kcefEnabled", "false");
        System.setProperty(prefix + "webUIEnabled", "false");
        System.setProperty(prefix + "authMode", password.isEmpty() ? "NONE" : "BASIC_AUTH");
        System.setProperty(prefix + "authUsername", USER);
        System.setProperty(prefix + "authPassword", password);
        // Before anything asks for a preference: Java's own store does not work on the phone.
        System.setProperty("java.util.prefs.PreferencesFactory", "FilePrefs$Factory");
        System.setProperty("harbor.prefs", root.resolve("prefs").toString());
        var main = Class.forName("suwayomi.tachidesk.MainKt").getMethod("main", String[].class);
        new Thread(null, () -> {
            try {
                main.invoke(null, (Object) new String[0]);
            } catch (Throwable error) {
                failure = error.getCause() == null ? error : error.getCause();
                failure.printStackTrace();
            }
        }, "suwayomi", 4 * 1024 * 1024).start();
    }
}
