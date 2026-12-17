struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// rustc drops the value at once; as a variable it would live to the end.
fn main() {
    let _ = D { id: 1 };
    println!("{}", 0);
}
