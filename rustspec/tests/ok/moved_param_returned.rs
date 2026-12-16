struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn pass(d: D, e: D) -> D {
    d
}

// A parameter moved out is not dropped at the end of the function.
fn main() {
    let x = pass(D { id: 1 }, D { id: 2 });
    println!("{}", 0);
}
