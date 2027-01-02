import java.io.*;
import java.net.URLDecoder;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.prefs.*;

/**
 * Java's preferences kept in plain files. The iPhone's Java calls its system "Darwin", so it picks the Linux store,
 * whose native code is not built for iOS. One folder per node; the "harbor.prefs" property says where.
 */
public class FilePrefs extends AbstractPreferences {
    public static class Factory implements PreferencesFactory {
        private Preferences user, system;

        public synchronized Preferences userRoot() {
            return user != null ? user : (user = root("user"));
        }

        public synchronized Preferences systemRoot() {
            return system != null ? system : (system = root("system"));
        }

        private static Preferences root(String name) {
            return new FilePrefs(null, "", Path.of(System.getProperty("harbor.prefs"), name));
        }
    }

    private final Path folder;
    private final Properties values = new Properties();

    private FilePrefs(FilePrefs parent, String name, Path folder) {
        super(parent, name);
        this.folder = folder;
        newNode = !Files.isDirectory(folder);
        try {
            Files.createDirectories(folder);
            Path file = folder.resolve("values.properties");
            if (Files.exists(file)) try (var in = Files.newBufferedReader(file)) {
                values.load(in);
            }
        } catch (IOException error) {
            throw new UncheckedIOException(error);
        }
    }

    private void save() {
        try {
            Files.createDirectories(folder);
            Path next = folder.resolve("values.tmp");
            try (var out = Files.newBufferedWriter(next)) {
                values.store(out, null);
            }
            Files.move(next, folder.resolve("values.properties"), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
        } catch (IOException error) {
            throw new UncheckedIOException(error);
        }
    }

    protected void putSpi(String key, String value) {
        values.setProperty(key, value);
        save();
    }

    protected String getSpi(String key) {
        return values.getProperty(key);
    }

    protected void removeSpi(String key) {
        values.remove(key);
        save();
    }

    protected String[] keysSpi() {
        return values.stringPropertyNames().toArray(new String[0]);
    }

    protected void removeNodeSpi() throws BackingStoreException {
        try {
            Files.deleteIfExists(folder.resolve("values.properties"));
            Files.deleteIfExists(folder);
        } catch (IOException error) {
            throw new BackingStoreException(error);
        }
    }

    // "n-" keeps a node called "." or "values.properties" from meaning something else on disk.
    protected AbstractPreferences childSpi(String name) {
        return new FilePrefs(this, name, folder.resolve("n-" + URLEncoder.encode(name, StandardCharsets.UTF_8)));
    }

    protected String[] childrenNamesSpi() throws BackingStoreException {
        try (var children = Files.newDirectoryStream(folder, "n-*")) {
            var names = new ArrayList<String>();
            for (var child : children) names.add(URLDecoder.decode(child.getFileName().toString().substring(2), StandardCharsets.UTF_8));
            return names.toArray(new String[0]);
        } catch (IOException error) {
            throw new BackingStoreException(error);
        }
    }

    // Every change is already on disk.
    protected void syncSpi() {
    }

    protected void flushSpi() {
    }
}
