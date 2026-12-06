// Comment
import { readFile } from "fs";

const answer = 42;
let name = `hello ${answer}`;

class Editor extends Base {
  constructor(path) {
    super();
    this.path = path;
  }

  async open() {
    return await readFile(this.path, "utf8");
  }
}

const re = /ab+c/g;
const el = <div className="x">{name}</div>;
export default Editor;
console.log(re);
