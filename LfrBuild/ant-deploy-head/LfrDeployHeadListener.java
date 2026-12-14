/**
 * Managed by lfrTools (LfrBuild/ant-deploy-head). _lfrDeployHeadInstall builds
 * it into ~/.ant/lib/lfr-deploy-head.jar, and ~/.antrc adds it with -listener.
 *
 * The Ant twin of LfrBuild/lfr-deploy-head.gradle, for the deploy target of the
 * portal core (portal-kernel, portal-impl, util-*). That target copies
 * ${jar.file}.jar into ${deploy.dir}. Before the target, the listener saves the
 * jar of the build in <bundle>/.lfr-deploy-orig. After it, it adds a line to
 * <bundle>/.lfr-deploy-head if the jar changed. A failure here never fails the
 * build.
 */

import java.io.File;
import java.io.FileWriter;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import org.apache.tools.ant.BuildEvent;
import org.apache.tools.ant.BuildListener;
import org.apache.tools.ant.Project;

public class LfrDeployHeadListener implements BuildListener {

	@Override
	public void buildFinished(BuildEvent buildEvent) {
	}

	@Override
	public void buildStarted(BuildEvent buildEvent) {
	}

	@Override
	public void messageLogged(BuildEvent buildEvent) {
	}

	@Override
	public void targetFinished(BuildEvent buildEvent) {
		try {
			if (!_isDeploy(buildEvent) || (buildEvent.getException() != null)) {
				return;
			}

			Project project = buildEvent.getProject();

			File target = _getTarget(project);

			if (target == null) {
				return;
			}

			File bundle = _getBundle(target.getParentFile());

			if (bundle == null) {
				return;
			}

			String key = target.getAbsolutePath();

			long[] before = _before.remove(key);

			long[] after = _getState(target);

			if ((after == null) ||
				((before != null) && (before[0] == after[0]) &&
				 (before[1] == after[1]))) {

				return;
			}

			File dir = project.getBaseDir();

			String head = _git(dir, "rev-parse", "HEAD");
			String status = _git(dir, "status", "--porcelain", "--", ".");
			String root = _git(dir, "rev-parse", "--show-toplevel");

			String state = "unknown";

			if (status != null) {
				state = status.isEmpty() ? "clean" : "dirty";
			}

			String module = dir.getAbsolutePath();

			if (root != null) {
				module = new File(
					root
				).toPath(
				).relativize(
					dir.toPath()
				).toString();
			}

			String line = String.join(
				" ", (head == null) ? "unknown" : head, state,
				LocalDateTime.now(
				).format(
					DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss")
				),
				module,
				bundle.toPath(
				).relativize(
					target.toPath()
				).toString());

			try (FileWriter fileWriter = new FileWriter(
					new File(bundle, ".lfr-deploy-head"), true)) {

				fileWriter.write(line + "\n");
			}
		}
		catch (Exception exception) {
			buildEvent.getProject(
			).log(
				"lfr-deploy-head: " + exception, Project.MSG_WARN
			);
		}
	}

	@Override
	public void targetStarted(BuildEvent buildEvent) {
		try {
			if (!_isDeploy(buildEvent)) {
				return;
			}

			File target = _getTarget(buildEvent.getProject());

			if (target == null) {
				return;
			}

			File bundle = _getBundle(target.getParentFile());

			if (bundle == null) {
				return;
			}

			_before.put(target.getAbsolutePath(), _getState(target));

			String path = bundle.toPath(
			).relativize(
				target.toPath()
			).toString();

			File orig = new File(bundle, ".lfr-deploy-orig/" + path);
			File absent = new File(
				bundle, ".lfr-deploy-orig/" + path + ".absent");

			if (orig.exists() || absent.exists()) {
				return;
			}

			orig.getParentFile(
			).mkdirs();

			if (target.isFile()) {
				Files.copy(
					target.toPath(), orig.toPath(),
					StandardCopyOption.COPY_ATTRIBUTES);
			}
			else {
				absent.createNewFile();
			}
		}
		catch (Exception exception) {
			buildEvent.getProject(
			).log(
				"lfr-deploy-head: " + exception, Project.MSG_WARN
			);
		}
	}

	@Override
	public void taskFinished(BuildEvent buildEvent) {
	}

	@Override
	public void taskStarted(BuildEvent buildEvent) {
	}

	private File _getBundle(File dir) {
		while (dir != null) {
			if (new File(dir, ".lfr-build-head").isFile()) {
				return dir;
			}

			dir = dir.getParentFile();
		}

		return null;
	}

	private long[] _getState(File file) {
		if (!file.isFile()) {
			return null;
		}

		return new long[] {file.lastModified(), file.length()};
	}

	private File _getTarget(Project project) {
		String deployDir = project.getProperty("deploy.dir");
		String jarFile = project.getProperty("jar.file");

		if ((deployDir == null) || (jarFile == null) ||
			deployDir.contains("${") || jarFile.contains("${")) {

			return null;
		}

		return new File(deployDir, jarFile + ".jar");
	}

	private String _git(File dir, String... args) {
		try {
			List<String> command = new ArrayList<>();

			command.add("git");
			command.add("-C");
			command.add(dir.getAbsolutePath());

			for (String arg : args) {
				command.add(arg);
			}

			Process process = new ProcessBuilder(
				command
			).redirectErrorStream(
				false
			).start();

			String out;

			try (InputStream inputStream = process.getInputStream()) {
				out = new String(
					inputStream.readAllBytes(), StandardCharsets.UTF_8
				).trim();
			}

			if (process.waitFor() != 0) {
				return null;
			}

			return out;
		}
		catch (Exception exception) {
			return null;
		}
	}

	private boolean _isDeploy(BuildEvent buildEvent) {
		if ((buildEvent.getTarget() == null) ||
			!"deploy".equals(
				buildEvent.getTarget(
				).getName())) {

			return false;
		}

		return true;
	}

	private final Map<String, long[]> _before = new HashMap<>();

}
