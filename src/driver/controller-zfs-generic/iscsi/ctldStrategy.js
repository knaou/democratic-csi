const _ = require("lodash");
const Handlebars = require("handlebars");

const ISCSI_ASSETS_NAME_PROPERTY_NAME = "democratic-csi:iscsi_assets_name";

class CtldStrategy {
  constructor(driver) {
    this.driver = driver;
  }

  async runWrapper(action, iqn, args = []) {
    const execClient = this.driver.getExecClient();
    const config = _.get(this.driver.options, "iscsi.shareStrategyCtld", {});
    const wrapperPath = config.wrapperPath || "/usr/local/bin/ctld-wrapper.sh";
    const sudoEnabled = config.sudoEnabled || false;

    let cmd = wrapperPath;
    let cmdArgs = [action, iqn, ...args];

    let fullCmd = cmd;
    let fullArgs = cmdArgs;
    if (sudoEnabled) {
      fullCmd = "sudo";
      fullArgs = [cmd, ...cmdArgs];
    }

    const command = execClient.buildCommand(fullCmd, fullArgs);
    this.driver.ctx.logger.verbose(`ctld-wrapper command: ${command}`);

    const response = await execClient.exec(command);
    this.driver.ctx.logger.verbose(`ctld-wrapper response: ${JSON.stringify(response)}`);

    if (response.code !== 0) {
      const error = new Error(
        `ctld-wrapper failed with exit code ${response.code}: ${response.stderr || response.stdout}`
      );
      error.exitCode = response.code;
      error.stdout = response.stdout;
      error.stderr = response.stderr;
      throw error;
    }

    return response;
  }

  async createShare(call, datasetName) {
    const zb = await this.driver.getZetabyte();
    const iscsiOptions = this.driver.options.iscsi || {};
    const config = iscsiOptions.shareStrategyCtld || {};

    let assetName;
    if (iscsiOptions.nameTemplate) {
      assetName = Handlebars.compile(iscsiOptions.nameTemplate)({
        name: call.request.name,
        parameters: call.request.parameters,
      });
    } else {
      assetName = zb.helpers.extractLeafName(datasetName);
    }

    if (iscsiOptions.namePrefix) {
      assetName = iscsiOptions.namePrefix + assetName;
    }
    if (iscsiOptions.nameSuffix) {
      assetName += iscsiOptions.nameSuffix;
    }
    assetName = assetName.toLowerCase();

    const basename = config.basename || iscsiOptions.basename || "iqn.2013-04.org.democratic-csi";
    const iqn = `${basename}:${assetName}`;
    const volPath = `/dev/zvol/${datasetName}`;

    const portalGroup = config.portalGroup || "pg0";
    const authGroup = config.authGroup || "no-authentication";

    await this.runWrapper("create", iqn, [volPath, portalGroup, authGroup]);

    // store this off to make delete process more bullet proof
    await zb.zfs.set(datasetName, {
      [ISCSI_ASSETS_NAME_PROPERTY_NAME]: assetName,
    });

    const volume_context = {
      node_attach_driver: "iscsi",
      portal: iscsiOptions.targetPortal || "",
      portals: iscsiOptions.targetPortals ? iscsiOptions.targetPortals.join(",") : "",
      interface: iscsiOptions.interface || "",
      iqn,
      lun: "0",
    };

    if (authGroup && authGroup !== "no-authentication") {
      volume_context.auth = "true";
      volume_context.discovery_auth = "true";
    }

    return volume_context;
  }

  async deleteShare(call, datasetName) {
    const zb = await this.driver.getZetabyte();
    const iscsiOptions = this.driver.options.iscsi || {};
    const config = iscsiOptions.shareStrategyCtld || {};

    let properties;
    try {
      properties = await zb.zfs.get(datasetName, [
        ISCSI_ASSETS_NAME_PROPERTY_NAME,
      ]);
    } catch (err) {
      if (err.toString().includes("dataset does not exist")) {
        return;
      }
      throw err;
    }

    properties = properties[datasetName];
    this.driver.ctx.logger.debug("zfs props data: %j", properties);

    let assetName = properties[ISCSI_ASSETS_NAME_PROPERTY_NAME].value;

    if (zb.helpers.isPropertyValueSet(assetName)) {
      // do nothing
    } else {
      assetName = zb.helpers.extractLeafName(datasetName);

      if (iscsiOptions.namePrefix) {
        assetName = iscsiOptions.namePrefix + assetName;
      }

      if (iscsiOptions.nameSuffix) {
        assetName += iscsiOptions.nameSuffix;
      }
    }

    assetName = assetName.toLowerCase();
    const basename = config.basename || iscsiOptions.basename || "iqn.2013-04.org.democratic-csi";
    const iqn = `${basename}:${assetName}`;

    await this.runWrapper("delete", iqn);
  }

  async getShare(call, datasetName) {
    const zb = await this.driver.getZetabyte();
    const iscsiOptions = this.driver.options.iscsi || {};
    const config = iscsiOptions.shareStrategyCtld || {};

    let properties;
    try {
      properties = await zb.zfs.get(datasetName, [
        ISCSI_ASSETS_NAME_PROPERTY_NAME,
      ]);
    } catch (err) {
      if (err.toString().includes("dataset does not exist")) {
        return null;
      }
      throw err;
    }

    properties = properties[datasetName];
    let assetName = properties[ISCSI_ASSETS_NAME_PROPERTY_NAME].value;

    if (zb.helpers.isPropertyValueSet(assetName)) {
      // do nothing
    } else {
      assetName = zb.helpers.extractLeafName(datasetName);

      if (iscsiOptions.namePrefix) {
        assetName = iscsiOptions.namePrefix + assetName;
      }

      if (iscsiOptions.nameSuffix) {
        assetName += iscsiOptions.nameSuffix;
      }
    }

    assetName = assetName.toLowerCase();
    const basename = config.basename || iscsiOptions.basename || "iqn.2013-04.org.democratic-csi";
    const iqn = `${basename}:${assetName}`;

    try {
      await this.runWrapper("check", iqn);
      return {
        iqn,
        lun: "0",
        portal: iscsiOptions.targetPortal || "",
        portals: iscsiOptions.targetPortals ? iscsiOptions.targetPortals.join(",") : "",
        interface: iscsiOptions.interface || "",
      };
    } catch (err) {
      if (err.exitCode !== 1) {
        throw err;
      }
      return null;
    }
  }
}

module.exports = CtldStrategy;
