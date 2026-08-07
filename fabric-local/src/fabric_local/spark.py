import os
import shutil
from pathlib import Path

from delta import configure_spark_with_delta_pip
from pyspark.sql import SparkSession

WINUTILS_VERSION = "hadoop-3.3.6"
PACKAGED_WINUTILS_HOME = Path(__file__).parent / "winutils" / WINUTILS_VERSION
USER_WINUTILS_HOME = Path.home() / ".winutils" / WINUTILS_VERSION


def _configure_windows_hadoop() -> None:
    """Make winutils available to Spark when running locally on Windows.

    A user-provided ``HADOOP_HOME`` takes precedence. Otherwise, install the
    bundled binaries under the user's home directory, where they remain usable
    after this package is installed from a wheel.
    """
    if os.name != "nt":
        return

    hadoop_home = os.environ.get("HADOOP_HOME")
    if not hadoop_home:
        if not (USER_WINUTILS_HOME / "bin" / "winutils.exe").is_file():
            shutil.copytree(
                PACKAGED_WINUTILS_HOME,
                USER_WINUTILS_HOME,
                dirs_exist_ok=True,
            )
        hadoop_home = str(USER_WINUTILS_HOME)
        os.environ["HADOOP_HOME"] = hadoop_home

    hadoop_bin = str(Path(hadoop_home) / "bin")
    path_entries = os.environ.get("PATH", "").split(os.pathsep)
    if hadoop_bin not in path_entries:
        os.environ["PATH"] = os.pathsep.join((hadoop_bin, *path_entries))


def fabric_spark_builder() -> SparkSession.Builder:
    """Create a small, fast Spark session intended for local iteration."""
    _configure_windows_hadoop()

    builder = (
        SparkSession.builder.config("spark.hadoop.fs.azure.account.auth.type", "Custom")
        .config(
            "spark.hadoop.fs.azure.account.oauth.provider.type",
            "com.fabric.auth.FabricUserTokenProvider",
        )
        .config("spark.sql.extensions", "io.delta.sql.DeltaSparkSessionExtension")
        .config(
            "spark.sql.catalog.spark_catalog",
            "org.apache.spark.sql.delta.catalog.DeltaCatalog",
        )
    )

    return configure_spark_with_delta_pip(
        builder,
        extra_packages=[
            "io.github.austinmreppert:fabric-hadoop-abfs-auth-provider:1.0.0",
            "org.apache.hadoop:hadoop-azure:3.3.4",
        ],
    )
