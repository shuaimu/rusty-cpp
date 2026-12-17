struct S {
    v: u8,
}

impl Drop for S {
    fn drop(&mut self) {
        println!("{}", self.v);
        self.v = self.v + 10;
        println!("{}", self.v);
    }
}

// A panic inside a Drop impl aborts too.
fn main() {
    let a = S { v: 1 };
    let b = S { v: 250 };
    println!("{}", 0);
}
