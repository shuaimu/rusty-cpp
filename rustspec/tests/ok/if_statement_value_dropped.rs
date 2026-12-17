struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// An `if` with a value, used as a statement, drops the value at once.
fn main() {
    let c = true;
    if c { D { id: 1 } } else { D { id: 2 } };
    println!("{}", 0);
}
